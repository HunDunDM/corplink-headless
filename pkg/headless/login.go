package headless

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"time"

	"github.com/overvenus/corplink-headless/pkg/proto"
	"github.com/skip2/go-qrcode"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

// Company matching and token creation require success in both response layers.
func loginData[T any](ctx context.Context, cli State, operation string, req *proto.HttpRequest, opts ...grpc.CallOption) (*T, error) {
	resp, err := callHTTP(ctx, cli, operation, req, opts...)
	if err != nil {
		return nil, err
	}
	if resp.Code != 0 {
		return nil, fmt.Errorf("%s rejected (%d)", operation, resp.Code)
	}
	var body struct {
		Code int `json:"code"`
		Data T   `json:"data"`
	}
	if err := json.Unmarshal([]byte(resp.Data), &body); err != nil {
		return nil, fmt.Errorf("invalid %s response", operation)
	}
	if body.Code != 0 {
		return nil, fmt.Errorf("%s rejected (%d)", operation, body.Code)
	}
	return &body.Data, nil
}

type companyInfo struct {
	Name             string `json:"name"`
	Domain           string `json:"domain"`
	EnableSelfSigned bool   `json:"enable_self_signed"`
	SelfSignedCert   string `json:"self_signed_cert"`
	EnablePublicKey  bool   `json:"enable_public_key"`
	PublicKey        string `json:"public_key"`
}

func setupCompany(ctx context.Context, cli State) error {
	data, err := json.Marshal(map[string]string{"code": cli.GetCompanyCode()})
	if err != nil {
		return err
	}
	match, err := loginData[companyInfo](ctx, cli, "match", &proto.HttpRequest{
		Method: "POST",
		Url:    "https://corplink.volcengine.cn/api/match?language=en",
		Data:   string(data),
	}, grpc.WaitForReady(true))
	if err != nil {
		return err
	}
	if err := cli.SetCompanyDomain(match.Domain); err != nil {
		return err
	}
	resp, err := cli.SetCompanyInfo(ctx, &proto.CompanyInfoRequest{
		Code:             cli.GetCompanyCode(),
		Name:             match.Name,
		Domain:           match.Domain,
		EnableSelfSigned: match.EnableSelfSigned,
		SelfSignedCert:   match.SelfSignedCert,
		EnablePublicKey:  match.EnablePublicKey,
		PublicKey:        match.PublicKey,
	})
	if err != nil {
		return fmt.Errorf("setCompanyInfo failed: %w", rpcFailure{err})
	}
	if resp.Code != 0 {
		return fmt.Errorf("setCompanyInfo rejected (%d)", resp.Code)
	}
	return nil
}

func probeLogin(ctx context.Context, cli State) (bool, error) {
	resp, err := getVPNList(ctx, cli)
	if err != nil {
		return false, fmt.Errorf("failed to check saved login: %w", err)
	}
	if resp.Code == 0 {
		return true, nil
	}
	ui := interactionFrom(ctx)
	if ui == nil {
		return false, nil
	}
	err = ui.RequireTerminal()
	if err == nil {
		return false, nil
	}

	// Only an expired login justifies suggesting a destructive sign-in reset.
	switch resp.Code {
	case 101:
		return false, fmt.Errorf("saved login expired (101): %w", err)
	case vpnListNotReady:
		return false, fmt.Errorf("VPN list is not ready (%d). Try again later", resp.Code)
	default:
		return false, fmt.Errorf("could not confirm saved login (GetVpnList code %d)", resp.Code)
	}
}

func loginToken(ctx context.Context, cli State) (string, error) {
	url, err := cli.Url("/api/login/token", nil)
	if err != nil {
		return "", fmt.Errorf("failed to get loginToken url: %w", err)
	}
	type tokenData struct {
		Token string `json:"token"`
	}
	data, err := loginData[tokenData](ctx, cli, "loginToken", &proto.HttpRequest{Method: "GET", Url: url})
	if err != nil {
		return "", err
	}
	if data.Token == "" {
		return "", errors.New("missing login token")
	}
	return data.Token, nil
}

func printLoginToken(ctx context.Context, cli State, token string) error {
	url, err := cli.Url("/api/token/verify/view", map[string]string{"token": token})
	if err != nil {
		return fmt.Errorf("failed to printLoginToken: %w", err)
	}
	qr, err := qrcode.New(url, qrcode.Low)
	if err != nil {
		return fmt.Errorf("failed to printLoginToken: %w", err)
	}

	message := "Scan this QR code with the Feilian app:\n" + qr.ToSmallString(false)
	if ui := interactionFrom(ctx); ui != nil {
		ui.Notify(message)
	} else {
		fmt.Println(message)
	}
	return nil
}

func checkLoginToken(ctx context.Context, cli State, token string) (string, error) {
	url, err := cli.Url("/api/login/token/check", map[string]string{
		"token":       token,
		"login_scene": "feilian",
	})
	if err != nil {
		return "", fmt.Errorf("failed to get checkLoginToken url: %w", err)
	}
	resp, err := callHTTP(ctx, cli, "verifyLoginToken", &proto.HttpRequest{Method: "GET", Url: url})
	if err != nil {
		return "", err
	}
	// Only the QR check may report 1005 while waiting for the phone.
	// The service can return it in either the RPC envelope or the JSON body.
	const scanPending = 1005
	if resp.Code != 0 && resp.Code != scanPending {
		return "", fmt.Errorf("verifyLoginToken rejected (%d)", resp.Code)
	}
	if resp.Code == scanPending && resp.Data == "" {
		return "pending", nil
	}
	var verify struct {
		Code   int    `json:"code"`
		Action string `json:"action"`
		Data   struct {
			Result string `json:"result"`
		} `json:"data"`
	}
	if err := json.Unmarshal([]byte(resp.Data), &verify); err != nil {
		return "", errors.New("invalid login status response")
	}
	if verify.Action == "alert" {
		return "", errors.New("sign-in rejected by the server")
	}
	if verify.Code != 0 && verify.Code != scanPending {
		return "", fmt.Errorf("verifyLoginToken rejected (%d)", verify.Code)
	}
	if resp.Code == scanPending || verify.Code == scanPending {
		switch verify.Data.Result {
		case "alert", "rejected", "cancelled", "expired":
			return verify.Data.Result, nil
		default:
			return "pending", nil
		}
	}
	return verify.Data.Result, nil
}

const (
	loginTimeout    = 10 * time.Minute
	qrLifetime      = time.Minute
	maxPollFailures = 3
)

var errQRExpired = errors.New("login QR code expired")

func waitForScan(ctx context.Context, cli State, token string) error {
	scanCtx, cancel := context.WithTimeout(ctx, qrLifetime)
	defer cancel()
	confirming := false
	failures := 0
	for {
		result, err := checkLoginToken(scanCtx, cli, token)
		if ctx.Err() != nil {
			return ctx.Err()
		}
		if scanCtx.Err() != nil {
			return errQRExpired
		}
		if err != nil {
			switch status.Code(err) {
			case codes.Unavailable, codes.DeadlineExceeded:
				failures++
				if failures >= maxPollFailures {
					return fmt.Errorf("login polling failed %d times: %w", failures, err)
				}
			default:
				return err
			}
		} else {
			failures = 0
			switch result {
			case "success":
				return nil
			case "expired":
				return errQRExpired
			case "alert", "rejected", "cancelled":
				return errors.New("sign-in declined")
			case "ensure":
				// Feilian stops the QR expiry timer once the phone has scanned it.
				// Keep the overall login deadline while waiting for approval.
				if !confirming {
					confirming = true
					cancel()
					scanCtx = ctx
					if ui := interactionFrom(ctx); ui != nil {
						ui.Notify("Confirm sign-in in the Feilian app.")
					}
				}
			}
		}
		if err := waitForPoll(scanCtx, 2*time.Second); err != nil {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			return errQRExpired
		}
	}
}

func login(ctx context.Context, cli State) error {
	ctx, cancel := context.WithTimeout(ctx, loginTimeout)
	defer cancel()

	if err := setupCompany(ctx, cli); err != nil {
		return err
	}
	hasLogin, err := probeLogin(ctx, cli)
	if err != nil {
		return err
	}
	if hasLogin {
		log.Print("Using saved login")
		return nil
	}
	for range 10 {
		if err := ctx.Err(); err != nil {
			return err
		}
		token, err := loginToken(ctx, cli)
		if err != nil {
			return fmt.Errorf("failed to get login token: %w", err)
		}
		if err := printLoginToken(ctx, cli, token); err != nil {
			return err
		}
		err = waitForScan(ctx, cli, token)
		if errors.Is(err, errQRExpired) {
			continue
		}
		if err != nil {
			return fmt.Errorf("waiting for login: %w", err)
		}
		log.Print("Login successful")
		return nil
	}
	return errors.New("login failed after 10 expired QR codes")
}
