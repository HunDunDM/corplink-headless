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

type loginState struct {
	usedSavedLogin bool
}

func Login() Step {
	return &loginState{}
}

//	{
//	    "code": 0,
//	    "action": "",
//	    "message": "",
//	    "data": {
//	        "name": "xxx",
//	        "zh_name": "xxx",
//	        "en_name": "xxx",
//	        "domain": "https://feilian.xxx.cn:3930",
//	        "enable_self_signed": false,
//	        "self_signed_cert": "",
//	        "enable_public_key": false,
//	        "public_key": "",
//	        "enable_spa": false,
//	        "spa_port": "",
//	        "enable_backup_domain": false,
//	        "backup_domain": ""
//	    }
//	}
type MatchResponse struct {
	Code    int    `json:"code"`
	Action  string `json:"action"`
	Message string `json:"message"`
	Data    struct {
		Name               string `json:"name"`
		ZhName             string `json:"zh_name"`
		EnName             string `json:"en_name"`
		Domain             string `json:"domain"`
		EnableSelfSigned   bool   `json:"enable_self_signed"`
		SelfSignedCert     string `json:"self_signed_cert"`
		EnablePublicKey    bool   `json:"enable_public_key"`
		PublicKey          string `json:"public_key"`
		EnableSpa          bool   `json:"enable_spa"`
		SpaPort            string `json:"spa_port"`
		EnableBackupDomain bool   `json:"enable_backup_domain"`
		BackupDomain       string `json:"backup_domain"`
	} `json:"data"`
}

func (s *loginState) matchCode(ctx context.Context, cli State) (*MatchResponse, error) {
	data, err := json.Marshal(map[string]string{"code": cli.GetCompanyCode()})
	if err != nil {
		return nil, err
	}
	resp, err := cli.Http(ctx, &proto.HttpRequest{
		Method: "POST",
		Url:    "https://corplink.volcengine.cn/api/match?language=en",
		Data:   string(data),
	}, grpc.WaitForReady(true))
	if err != nil {
		return nil, fmt.Errorf("match failed: %w", rpcFailure{err})
	}
	if resp.Code != 0 {
		return nil, fmt.Errorf("match rejected (%d)", resp.Code)
	}
	match := &MatchResponse{}
	if err := json.Unmarshal([]byte(resp.Data), match); err != nil {
		return nil, errors.New("invalid company match response")
	}
	if match.Code != 0 {
		return nil, fmt.Errorf("match rejected (%d)", match.Code)
	}
	return match, nil
}

func (s *loginState) setCompanyInfo(ctx context.Context, cli State, matchResp *MatchResponse) error {
	resp, err := cli.SetCompanyInfo(ctx, &proto.CompanyInfoRequest{
		Code:             cli.GetCompanyCode(),
		Name:             matchResp.Data.Name,
		Domain:           matchResp.Data.Domain,
		EnableSelfSigned: matchResp.Data.EnableSelfSigned,
		SelfSignedCert:   matchResp.Data.SelfSignedCert,
		EnablePublicKey:  matchResp.Data.EnablePublicKey,
		PublicKey:        matchResp.Data.PublicKey,
	})
	if err != nil {
		return fmt.Errorf("setCompanyInfo failed: %w", rpcFailure{err})
	}
	if resp.Code != 0 {
		return fmt.Errorf("setCompanyInfo rejected (%d)", resp.Code)
	}
	return nil
}

func (s *loginState) probeLogin(ctx context.Context, cli State) (bool, error) {
	resp, err := getVPNList(ctx, cli)
	if err != nil {
		return false, fmt.Errorf("failed to probeLogin: %w", err)
	}
	return resp.Code == 0, nil
}

//	{
//	    "code": 0,
//	    "action": "",
//	    "message": "",
//	    "data": {
//	        "token": "AYYXXXyyyyZZZZxxxxxxUUUUUAAAAssssstcnNNN"
//	    }
//	}
type LoginResponse struct {
	Code    int    `json:"code"`
	Action  string `json:"action"`
	Message string `json:"message"`
	Data    struct {
		Token string `json:"token"`
	} `json:"data"`
}

func (s *loginState) loginToken(ctx context.Context, cli State) (string, error) {
	url, err := cli.Url("/api/login/token", nil)
	if err != nil {
		return "", fmt.Errorf("failed to get loginToken url: %w", err)
	}
	resp, err := cli.Http(ctx, &proto.HttpRequest{
		Method: "GET",
		Url:    url,
	})
	if err != nil {
		return "", fmt.Errorf("loginToken failed: %w", rpcFailure{err})
	}
	if resp.Code != 0 {
		return "", fmt.Errorf("loginToken rejected (%d)", resp.Code)
	}
	login := &LoginResponse{}
	if err := json.Unmarshal([]byte(resp.Data), login); err != nil {
		return "", errors.New("invalid login token response")
	}
	if login.Code != 0 {
		return "", fmt.Errorf("loginToken rejected (%d)", login.Code)
	}
	if login.Data.Token == "" {
		return "", errors.New("missing login token")
	}
	return login.Data.Token, nil
}

func (s *loginState) printLoginToken(ctx context.Context, cli State, token string) error {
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

//	{
//	    "code": 0,
//	    "action": "",
//	    "message": "",
//	    "data": {
//	        "result": "success"
//	    }
//	}
type CheckLoginTokenResponse struct {
	Code    int    `json:"code"`
	Action  string `json:"action"`
	Message string `json:"message"`
	Data    struct {
		Result string `json:"result"`
	} `json:"data"`
}

func (s *loginState) checkLoginToken(ctx context.Context, cli State, token string) (string, error) {
	url, err := cli.Url("/api/login/token/check", map[string]string{
		"token":       token,
		"login_scene": "feilian",
	})
	if err != nil {
		return "", fmt.Errorf("failed to get checkLoginToken url: %w", err)
	}
	resp, err := cli.Http(ctx, &proto.HttpRequest{
		Method: "GET",
		Url:    url,
	})
	if err != nil {
		return "", fmt.Errorf("verifyLoginToken failed: %w", rpcFailure{err})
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
	verify := &CheckLoginTokenResponse{}
	if err := json.Unmarshal([]byte(resp.Data), verify); err != nil {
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

func (s *loginState) waitForScan(ctx context.Context, cli State, token string) error {
	scanCtx, cancel := context.WithTimeout(ctx, qrLifetime)
	defer cancel()
	confirming := false
	failures := 0
	for {
		result, err := s.checkLoginToken(scanCtx, cli, token)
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

func (s *loginState) Execute(ctx context.Context, cli State) error {
	ctx, cancel := context.WithTimeout(ctx, loginTimeout)
	defer cancel()

	match, err := s.matchCode(ctx, cli)
	if err != nil {
		return err
	}
	if err := cli.SetCompanyDomain(match.Data.Domain); err != nil {
		return err
	}
	if err := s.setCompanyInfo(ctx, cli, match); err != nil {
		return err
	}
	hasLogin, err := s.probeLogin(ctx, cli)
	if err != nil {
		return err
	}
	if hasLogin {
		s.usedSavedLogin = true
		log.Print("Using saved login")
		return nil
	}
	if ui := interactionFrom(ctx); ui != nil {
		if err := ui.RequireTerminal(); err != nil {
			return err
		}
	}
	for range 10 {
		if err := ctx.Err(); err != nil {
			return err
		}
		token, err := s.loginToken(ctx, cli)
		if err != nil {
			return fmt.Errorf("failed to get login token: %w", err)
		}
		if err := s.printLoginToken(ctx, cli, token); err != nil {
			return err
		}
		err = s.waitForScan(ctx, cli, token)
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
