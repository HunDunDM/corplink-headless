package headless

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/overvenus/corplink-headless/pkg/proto"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

const (
	mfaRequired     = 3002
	mfaTimeout      = 5 * time.Minute
	vpnMFAScene     = "vpn"
	mfaResendDelay  = time.Minute
	maxCodeAttempts = 3
)

type mfaResponse struct {
	Code int `json:"code"`
	Data struct {
		Types    []string `json:"types"`
		VPNTypes []string `json:"vpn_types"`
		VPNType  string   `json:"vpn_type"`
	} `json:"data"`
}

type mfaRejection int

func (e mfaRejection) Error() string {
	return fmt.Sprintf("server rejected the request (%d)", e)
}

func callMFA(ctx context.Context, cli State, path string, body map[string]string) (mfaResponse, error) {
	var result mfaResponse
	req := &proto.HttpRequest{Method: "GET"}
	var query map[string]string
	if body == nil {
		query = map[string]string{"mfa_scene": vpnMFAScene}
	} else {
		body["mfa_scene"] = vpnMFAScene
		data, err := json.Marshal(body)
		if err != nil {
			return result, err
		}
		req.Method, req.Data = "POST", string(data)
	}
	u, err := cli.Url(path, query)
	if err != nil {
		return result, err
	}
	req.Url = u
	resp, err := cli.Http(ctx, req)
	if err != nil {
		return result, fmt.Errorf("MFA request failed with gRPC status %s", status.Code(err))
	}
	if resp.GetCode() != 0 {
		return result, mfaRejection(resp.GetCode())
	}
	if data := strings.TrimSpace(resp.GetData()); data != "" {
		if err := json.Unmarshal([]byte(data), &result); err != nil {
			return result, errors.New("could not decode the MFA response")
		}
		if result.Code != 0 {
			return result, mfaRejection(result.Code)
		}
	}
	return result, nil
}

func completeMFA(ctx context.Context, cli State) (err error) {
	session := startupSession(ctx)
	if session == nil {
		return errors.New("run make start to complete VPN verification")
	}
	session.publish(startProgress, "VPN requires two-step verification.", nil)
	// A background start can reach this point at macOS login. Wait for the
	// terminal before sending a message or prompting the Feilian app.
	for !session.watching.Load() {
		if err := waitForPoll(ctx); err != nil {
			return err
		}
	}
	ctx, cancel := context.WithTimeout(ctx, mfaTimeout)
	defer cancel()
	defer func() {
		if err != nil && errors.Is(ctx.Err(), context.DeadlineExceeded) {
			err = errors.New("timed out waiting for VPN verification")
		}
	}()
	response, err := callMFA(ctx, cli, "/api/mfa/type", nil)
	if err != nil {
		return fmt.Errorf("failed to load verification methods: %w", err)
	}
	types := response.Data.Types
	if len(types) == 0 {
		types = response.Data.VPNTypes
	}
	if len(types) == 0 {
		types = []string{response.Data.VPNType}
	}
	var available []string
	for _, method := range types {
		method = strings.ToLower(strings.TrimSpace(method))
		if slices.Contains([]string{"otp", "email", "mobile", "push"}, method) && !slices.Contains(available, method) {
			available = append(available, method)
		}
	}
	if len(available) == 0 {
		return errors.New("the server offered no supported VPN verification method")
	}

	for {
		method := available[0]
		if len(available) > 1 {
			instruction := fmt.Sprintf("Verification method [%s] (Enter for %s): ", strings.Join(available, "/"), method)
			prompt := instruction
			for {
				choice, err := session.prompt(ctx, startChooseMFA, prompt)
				if err != nil {
					return err
				}
				if choice == "" {
					break
				}
				if choice = strings.ToLower(choice); slices.Contains(available, choice) {
					method = choice
					break
				}
				prompt = "Choose an available method. " + instruction
			}
		}
		if method != "push" {
			return verifyCode(ctx, cli, session, method)
		}
		err := confirmPush(ctx, cli, session)
		if status.Code(err) != codes.Unimplemented || len(available) == 1 {
			return err
		}
		available = slices.DeleteFunc(available, func(method string) bool { return method == "push" })
		session.publish(startProgress, "Push is unavailable. Continue with a verification code.", nil)
	}
}

func verifyCode(ctx context.Context, cli State, session *startSession, method string) error {
	instruction := "Enter the code from the Feilian app: "
	switch method {
	case "email":
		instruction = "Enter the email code (or type resend): "
	case "mobile":
		instruction = "Enter the SMS code (or type resend): "
	}
	send := func() error {
		_, err := callMFA(ctx, cli, "/api/mfa/code/send", map[string]string{"code_type": method})
		return err
	}
	canResend := method == "email" || method == "mobile"
	var sentAt time.Time
	if canResend {
		if err := send(); err != nil {
			return fmt.Errorf("failed to send verification code: %w", err)
		}
		sentAt = time.Now()
	}

	prompt := instruction
	var lastRejection error
	for attempts := 0; attempts < maxCodeAttempts; {
		code, err := session.prompt(ctx, startEnterCode, prompt)
		if err != nil {
			return err
		}
		if code == "" {
			prompt = instruction
			continue
		}
		if canResend && strings.EqualFold(code, "resend") {
			if remaining := mfaResendDelay - time.Since(sentAt); remaining > 0 {
				prompt = fmt.Sprintf("You can resend in %s. %s", remaining.Round(time.Second), instruction)
				continue
			}
			if err := send(); err != nil {
				return fmt.Errorf("failed to resend verification code: %w", err)
			}
			sentAt = time.Now()
			prompt = "New code sent. " + instruction
			continue
		}

		_, err = callMFA(ctx, cli, "/api/mfa/code/verify", map[string]string{"code_type": method, "code": code})
		if err == nil {
			return nil
		}
		if _, rejected := errors.AsType[mfaRejection](err); !rejected {
			return err
		}
		lastRejection = err
		attempts++
		prompt = "Code rejected. " + instruction
	}
	return fmt.Errorf("verification failed after %d attempts: %w", maxCodeAttempts, lastRejection)
}

func confirmPush(ctx context.Context, cli State, session *startSession) error {
	ctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	defer cancel()
	stream, err := cli.SendPushConfirm(ctx, &proto.PushConfirmRequest{Scene: vpnMFAScene})
	if err != nil {
		return fmt.Errorf("could not start push verification: %w", err)
	}
	for {
		response, err := stream.Recv()
		if err != nil {
			return fmt.Errorf("push verification did not complete: %w", err)
		}
		switch code := response.GetCode(); code {
		case 0:
			session.publish(startProgress, "Approve the sign-in in the Feilian app.", nil)
		case 1:
			return nil
		case 2:
			return errors.New("push verification was declined")
		case 3:
			return errors.New("push verification expired")
		default:
			return fmt.Errorf("unexpected push verification status %d", code)
		}
	}
}
