package headless

import (
	"context"
	"errors"
	"fmt"
	"log"
	"time"

	"github.com/overvenus/corplink-headless/pkg/proto"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

type connectState struct{}

const (
	// Feilian can report that its VPN probe has not completed yet immediately
	// after login. The service needs a little time to populate the list before
	// ConnectVpn can succeed.
	vpnListNotReady = 20210032
)

type vpnRejection int32

func (code vpnRejection) Error() string {
	return fmt.Sprintf("rejected (%d)", code)
}

var errVPNConnectTimeout = errors.New("VPN connection timed out")

var vpnListRetryDelays = [...]time.Duration{
	5 * time.Second,
	5 * time.Second,
	10 * time.Second,
	10 * time.Second,
}

func Connect() Step {
	return &connectState{}
}

// Feilian can accept RPCs before it finishes restoring a saved session.
// Retry only the read-only list query. Callers interpret business codes.
func getVPNList(ctx context.Context, cli State) (*proto.VpnListResponse, error) {
	delays := [...]time.Duration{2 * time.Second, 4 * time.Second}
	for attempt := 0; ; attempt++ {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		resp, err := cli.GetVpnList(ctx, &proto.EmptyRequest{})
		if err == nil {
			return resp, nil
		}
		if ctx.Err() != nil {
			return nil, ctx.Err()
		}
		code := status.Code(err)
		if attempt == len(delays) || (code != codes.DeadlineExceeded && code != codes.Unavailable) {
			return nil, rpcFailure{err}
		}
		delay := delays[attempt]
		log.Printf("GetVpnList failed (%d/%d): %s, retrying in %s", attempt+1, len(delays)+1, code, delay)
		if err := waitForPoll(ctx, delay); err != nil {
			return nil, err
		}
	}
}

func (s *connectState) connectVPN(ctx context.Context, cli State) error {
	resp, err := cli.ConnectVpn(ctx, &proto.ConnectVpnRequest{
		Server: int32(cli.GetVPNServerID()), // -1 means auto
		Mode:   cli.GetVPNMode(),
	})
	if err != nil {
		return fmt.Errorf("failed to connectVPN: %w", rpcFailure{err})
	}
	if resp.GetCode() != 0 {
		return fmt.Errorf("ConnectVpn %w", vpnRejection(resp.GetCode()))
	}
	return nil
}

func (s *connectState) connectVPNWithRetry(ctx context.Context, cli State) error {
	const maxMFARounds = 2
	mfaRounds := 0
	for retry := 0; ; {
		err := s.connectVPN(ctx, cli)
		if err == nil {
			return nil
		}
		if errors.Is(err, vpnRejection(mfaRequired)) && mfaRounds < maxMFARounds {
			mfaRounds++
			if err := completeMFA(ctx, cli); err != nil {
				return fmt.Errorf("VPN verification failed: %w", err)
			}
			if ui := interactionFrom(ctx); ui != nil {
				ui.Notify("Verification complete. Connecting VPN…")
			}
			continue
		}
		if !errors.Is(err, vpnRejection(vpnListNotReady)) || retry == len(vpnListRetryDelays) {
			return fmt.Errorf("failed to connect: %w", err)
		}

		delay := vpnListRetryDelays[retry]
		retry++
		log.Printf("VPN list is not ready (%d), retrying connection in %s (%d/%d)", vpnListNotReady, delay, retry, len(vpnListRetryDelays))
		if err := waitForPoll(ctx, delay); err != nil {
			return fmt.Errorf("failed to connect: %w", err)
		}
		resp, err := getVPNList(ctx, cli)
		if err != nil {
			return fmt.Errorf("failed to refresh VPN list: %w", err)
		}
		if resp.GetCode() != 0 {
			return fmt.Errorf("GetVpnList %w", vpnRejection(resp.GetCode()))
		}
	}
}

func GetVpnStatus(ctx context.Context, cli State) (bool, error) {
	status, err := vpnStatus(ctx, cli)
	return status == proto.VpnStatus_Connected, err
}

func vpnStatus(ctx context.Context, cli State) (proto.VpnStatus, error) {
	resp, err := cli.GetVpnStatus(ctx, &proto.EmptyRequest{})
	if err != nil {
		return 0, fmt.Errorf("failed to getVpnStatus: %w", rpcFailure{err})
	}
	if resp.GetCode() != 0 {
		return 0, fmt.Errorf("GetVpnStatus %w", vpnRejection(resp.GetCode()))
	}
	data := resp.GetData()
	if data == nil {
		return 0, fmt.Errorf("failed to getVpnStatus: response has no VPN status data")
	}
	return data.GetStatus(), nil
}

func (s *connectState) Execute(ctx context.Context, cli State) error {
	resp, err := getVPNList(ctx, cli)
	if err != nil {
		return fmt.Errorf("failed to list VPNs: %w", err)
	}
	if resp.GetCode() != 0 {
		return fmt.Errorf("GetVpnList %w", vpnRejection(resp.GetCode()))
	}
	if err := s.connectVPNWithRetry(ctx, cli); err != nil {
		return err
	}

	ctx, cancel := context.WithTimeout(ctx, time.Minute)
	defer cancel()
	const maxStatusChecks = 60
	for attempt := range maxStatusChecks {
		if attempt > 0 {
			if err := waitForPoll(ctx, time.Second); err != nil {
				return fmt.Errorf("VPN connection did not complete: %w", err)
			}
		}
		if connected, err := GetVpnStatus(ctx, cli); err != nil {
			return fmt.Errorf("failed to get VPN status: %w", err)
		} else if connected {
			log.Print("VPN connected")
			return nil
		}
	}
	return fmt.Errorf("%w after %d status checks", errVPNConnectTimeout, maxStatusChecks)
}
