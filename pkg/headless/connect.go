package headless

import (
	"context"
	"crypto/hmac"
	"crypto/sha1"
	"encoding/base32"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"log"
	"os"
	"strings"
	"time"

	"github.com/overvenus/corplink-headless/pkg/proto"
)

const totpSecretFile = "/opt/Corplink/totp.secret"

type connectState struct{}

func Connect() Step {
	return &connectState{}
}

func (s *connectState) listVPN(ctx context.Context, cli State) error {
	resp, err := cli.GetVpnList(ctx, &proto.EmptyRequest{})
	if err != nil {
		return fmt.Errorf("failed to connectVPN: %w", err)
	}
	log.Printf("VPN list: %s", resp)
	return nil
}

func loadTOTPSecret() (string, error) {
	if secret := strings.TrimSpace(os.Getenv("CORPLINK_TOTP_SECRET")); secret != "" {
		return secret, nil
	}
	data, err := os.ReadFile(totpSecretFile)
	if err != nil {
		return "", fmt.Errorf("no TOTP secret (set CORPLINK_TOTP_SECRET or %s): %w", totpSecretFile, err)
	}
	secret := strings.TrimSpace(string(data))
	if secret == "" {
		return "", fmt.Errorf("empty TOTP secret in %s", totpSecretFile)
	}
	return secret, nil
}

func generateTOTP(secret string) (string, error) {
	secret = strings.ToUpper(strings.TrimSpace(secret))
	if pad := len(secret) % 8; pad != 0 {
		secret += strings.Repeat("=", 8-pad)
	}
	key, err := base32.StdEncoding.DecodeString(secret)
	if err != nil {
		return "", fmt.Errorf("decode TOTP secret: %w", err)
	}
	var counter [8]byte
	binary.BigEndian.PutUint64(counter[:], uint64(time.Now().Unix()/30))
	mac := hmac.New(sha1.New, key)
	mac.Write(counter[:])
	sum := mac.Sum(nil)
	offset := sum[len(sum)-1] & 0x0f
	value := (uint32(sum[offset])&0x7f)<<24 |
		uint32(sum[offset+1])<<16 |
		uint32(sum[offset+2])<<8 |
		uint32(sum[offset+3])
	return fmt.Sprintf("%06d", value%1000000), nil
}

func (s *connectState) verifyMFA(ctx context.Context, cli State) error {
	secret, err := loadTOTPSecret()
	if err != nil {
		return err
	}
	code, err := generateTOTP(secret)
	if err != nil {
		return err
	}
	verifyURL, err := cli.Url("/api/mfa/code/verify", nil)
	if err != nil {
		return fmt.Errorf("failed to build mfa verify url: %w", err)
	}
	body, err := json.Marshal(map[string]string{
		"mfa_scene": "vpn",
		"code":      code,
		"code_type": "otp",
	})
	if err != nil {
		return err
	}
	resp, err := cli.Http(ctx, &proto.HttpRequest{Method: "POST", Url: verifyURL, Data: string(body)})
	if err != nil {
		return fmt.Errorf("mfa verify request failed: %w", err)
	}
	if resp.Code != 0 {
		return fmt.Errorf("mfa verify failed: %s", resp.Message)
	}
	var result struct {
		Code    int    `json:"code"`
		Message string `json:"message"`
		Data    struct {
			Result string `json:"result"`
		} `json:"data"`
	}
	if err := json.Unmarshal([]byte(resp.Data), &result); err != nil {
		return fmt.Errorf("mfa verify response decode: %w", err)
	}
	if result.Code != 0 || result.Data.Result != "success" {
		return fmt.Errorf("mfa verify rejected: code=%d message=%s result=%s", result.Code, result.Message, result.Data.Result)
	}
	log.Printf("2-step verification succeeded")
	return nil
}

func (s *connectState) connectVPN(ctx context.Context, cli State) error {
	req := &proto.ConnectVpnRequest{
		Server: int32(cli.GetVPNServerID()), // -1 means auto
		Mode:   cli.GetVPNMode(),
	}
	resp, err := cli.ConnectVpn(ctx, req)
	if err != nil {
		return fmt.Errorf("failed to connectVPN: %w", err)
	}
	if resp.Code == 3002 {
		if err := s.verifyMFA(ctx, cli); err != nil {
			return fmt.Errorf("failed to connectVPN (2-step verification): %w", err)
		}
		resp, err = cli.ConnectVpn(ctx, req)
		if err != nil {
			return fmt.Errorf("failed to connectVPN after 2-step verification: %w", err)
		}
	}
	if resp.Code != 0 {
		return fmt.Errorf("failed to connectVPN: %s", resp.Message)
	}
	return nil
}

func GetVpnStatus(ctx context.Context, cli State) (bool, error) {
	resp, err := cli.GetVpnStatus(ctx, &proto.EmptyRequest{})
	if err != nil {
		return false, fmt.Errorf("failed to getVpnStatus: %w", err)
	}
	if resp.GetCode() != 0 {
		return false, fmt.Errorf("failed to getVpnStatus: %s", resp.GetMessage())
	}
	data := resp.GetData()
	if data == nil {
		return false, fmt.Errorf("failed to getVpnStatus: response has no VPN status data")
	}
	return data.GetStatus() == proto.VpnStatus_Connected, nil
}

func (s *connectState) Execute(ctx context.Context, cli State) error {
	ctx, cancel := context.WithTimeout(ctx, time.Minute)
	defer cancel()

	if err := s.listVPN(ctx, cli); err != nil {
		return fmt.Errorf("failed to listVPN: %w", err)
	}
	if err := s.connectVPN(ctx, cli); err != nil {
		return fmt.Errorf("failed to connect: %w", err)
	}
	const maxStatusChecks = 60
	for attempt := range maxStatusChecks {
		if attempt > 0 {
			if err := waitForPoll(ctx); err != nil {
				return fmt.Errorf("VPN connection did not complete: %w", err)
			}
		}
		if connected, err := GetVpnStatus(ctx, cli); err != nil {
			return fmt.Errorf("failed to get VPN status: %w", err)
		} else if connected {
			log.Printf("%s VPN connected, company code: %s", time.Now().Format(time.DateTime), cli.GetCompanyCode())
			return nil
		}
	}
	return fmt.Errorf("VPN connection timed out after %d status checks", maxStatusChecks)
}
