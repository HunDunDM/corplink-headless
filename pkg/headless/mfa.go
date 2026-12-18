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

type mfaMethods struct {
	Types    []string `json:"types"`
	VPNTypes []string `json:"vpn_types"`
	VPNType  string   `json:"vpn_type"`
}

type mfaRejection int

const (
	mfaWrongCode    mfaRejection = 1005
	mfaAttemptLimit mfaRejection = 3025
)

func (e mfaRejection) Error() string {
	switch e {
	case mfaWrongCode:
		return "incorrect verification code (1005)"
	case mfaAttemptLimit:
		return "verification attempt limit reached (3025)"
	case 101:
		return "login expired (101)"
	case 403:
		return "verification not authorized (403)"
	}
	return fmt.Sprintf("server rejected the request (%d)", e)
}

// Feilian accepts both a {code, data} envelope and a direct payload.
// Sending and verifying a code can succeed without a response body.
func decodeMFAResponse(data string) (json.RawMessage, error) {
	data = strings.TrimSpace(data)
	if data == "" {
		return nil, nil
	}
	var fields map[string]json.RawMessage
	if err := json.Unmarshal([]byte(data), &fields); err != nil || fields == nil {
		return nil, errors.New("invalid MFA response")
	}
	raw, wrapped := fields["code"]
	if !wrapped {
		return json.RawMessage(data), nil
	}
	var code *mfaRejection
	if err := json.Unmarshal(raw, &code); err != nil || code == nil {
		return nil, errors.New("invalid MFA response code")
	}
	if *code != 0 {
		return nil, *code
	}
	return fields["data"], nil
}

func callMFA(ctx context.Context, cli State, path string, body map[string]string) (json.RawMessage, error) {
	req := &proto.HttpRequest{Method: "GET"}
	var query map[string]string
	if body == nil {
		query = map[string]string{"mfa_scene": vpnMFAScene}
	} else {
		body["mfa_scene"] = vpnMFAScene
		data, err := json.Marshal(body)
		if err != nil {
			return nil, err
		}
		req.Method, req.Data = "POST", string(data)
	}
	u, err := cli.Url(path, query)
	if err != nil {
		return nil, err
	}
	req.Url = u
	resp, err := cli.Http(ctx, req)
	if err != nil {
		return nil, fmt.Errorf("MFA request failed: %w", rpcFailure{err})
	}
	if resp == nil {
		return nil, errors.New("missing MFA RPC response")
	}
	if resp.GetCode() != 0 {
		return nil, mfaRejection(resp.GetCode())
	}
	return decodeMFAResponse(resp.GetData())
}

func completeMFA(ctx context.Context, cli State) (err error) {
	ui := interactionFrom(ctx)
	if ui == nil {
		return errors.New("run make start to complete VPN verification")
	}
	ui.Notify("VPN requires two-step verification.")
	// A background start can reach this point at macOS login. Wait for the
	// terminal before sending a message or prompting the Feilian app.
	if err := ui.WaitForTerminal(ctx); err != nil {
		return err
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
	var methods mfaMethods
	if err := json.Unmarshal(response, &methods); err != nil {
		return errors.New("invalid MFA verification methods")
	}
	types := methods.Types
	if len(types) == 0 {
		types = methods.VPNTypes
	}
	if len(types) == 0 {
		types = []string{methods.VPNType}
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
				choice, err := ui.Choose(ctx, prompt)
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
			return verifyCode(ctx, cli, ui, method)
		}
		err := confirmPush(ctx, cli, ui)
		if status.Code(err) != codes.Unimplemented || len(available) == 1 {
			return err
		}
		available = slices.DeleteFunc(available, func(method string) bool { return method == "push" })
		ui.Notify("Push is unavailable. Continue with a verification code.")
	}
}

func verifyCode(ctx context.Context, cli State, ui Interaction, method string) error {
	instruction := "Enter the six-digit code from the Feilian app: "
	switch method {
	case "email":
		instruction = "Enter the six-digit email code (or type resend): "
	case "mobile":
		instruction = "Enter the six-digit SMS code (or type resend): "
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
		code, err := ui.ReadCode(ctx, prompt)
		if err != nil {
			return err
		}
		code = strings.TrimSpace(code)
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
		if len(code) != 6 || strings.Trim(code, "0123456789") != "" {
			prompt = "Expected six digits. " + instruction
			continue
		}

		_, err = callMFA(ctx, cli, "/api/mfa/code/verify", map[string]string{"code_type": method, "code": code})
		if err == nil {
			return nil
		}
		if !errors.Is(err, mfaWrongCode) {
			return err
		}
		lastRejection = err
		attempts++
		prompt = "Incorrect code. " + instruction
	}
	return fmt.Errorf("verification failed after %d attempts: %w", maxCodeAttempts, lastRejection)
}

func confirmPush(ctx context.Context, cli State, ui Interaction) error {
	ctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	defer cancel()
	stream, err := cli.SendPushConfirm(ctx, &proto.PushConfirmRequest{Scene: vpnMFAScene})
	if err != nil {
		return fmt.Errorf("could not start push verification: %w", rpcFailure{err})
	}
	for {
		response, err := stream.Recv()
		if err != nil {
			return fmt.Errorf("push verification did not complete: %w", rpcFailure{err})
		}
		switch code := response.GetCode(); code {
		case 0:
			ui.Notify("Approve the sign-in in the Feilian app.")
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
