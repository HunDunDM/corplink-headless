package headless

import (
	"context"
	"fmt"
	"log"
	"time"

	"github.com/overvenus/corplink-headless/pkg/proto"
)

type connectState struct{}

func Connect() Step {
	return &connectState{}
}

func (s *connectState) listVPN(ctx context.Context, cli State) error {
	resp, err := cli.GetVpnList(ctx, &proto.EmptyRequest{})
	if err != nil {
		return fmt.Errorf("failed to list VPNs: %w", rpcFailure{err})
	}
	if resp.GetCode() != 0 {
		return fmt.Errorf("GetVpnList rejected (%d)", resp.GetCode())
	}
	return nil
}

func (s *connectState) connectVPN(ctx context.Context, cli State) (int32, error) {
	resp, err := cli.ConnectVpn(ctx, &proto.ConnectVpnRequest{
		Server: int32(cli.GetVPNServerID()), // -1 means auto
		Mode:   cli.GetVPNMode(),
	})
	if err != nil {
		return 0, fmt.Errorf("failed to connectVPN: %w", rpcFailure{err})
	}
	if resp.GetCode() != 0 {
		return resp.GetCode(), fmt.Errorf("ConnectVpn rejected (%d)", resp.GetCode())
	}
	return 0, nil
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
		return 0, fmt.Errorf("GetVpnStatus rejected (%d)", resp.GetCode())
	}
	data := resp.GetData()
	if data == nil {
		return 0, fmt.Errorf("failed to getVpnStatus: response has no VPN status data")
	}
	return data.GetStatus(), nil
}

func (s *connectState) Execute(ctx context.Context, cli State) error {
	if err := s.listVPN(ctx, cli); err != nil {
		return fmt.Errorf("failed to listVPN: %w", err)
	}
	const maxMFARounds = 2
	for rounds := 0; ; rounds++ {
		code, err := s.connectVPN(ctx, cli)
		if err == nil {
			break
		}
		if code != mfaRequired || rounds == maxMFARounds {
			return fmt.Errorf("failed to connect: %w", err)
		}
		if err := completeMFA(ctx, cli); err != nil {
			return fmt.Errorf("VPN verification failed: %w", err)
		}
		if ui := interactionFrom(ctx); ui != nil {
			ui.Notify("Verification complete. Connecting VPN…")
		}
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
	return fmt.Errorf("VPN connection timed out after %d status checks", maxStatusChecks)
}
