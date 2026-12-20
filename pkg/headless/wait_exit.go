package headless

import (
	"context"
	"errors"
	"fmt"
	"log"
	"time"

	"github.com/overvenus/corplink-headless/pkg/proto"
)

const maxVPNStatusFailures = 3

var (
	errVPNDisconnected      = errors.New("VPN disconnected")
	errVPNStatusUnavailable = errors.New("VPN status temporarily unavailable")
)

type waitExit struct {
	recover bool
}

func WaitExit() Step {
	return &waitExit{}
}

func waitExitAndRecover() Step {
	return &waitExit{recover: true}
}

func (s *waitExit) Execute(ctx context.Context, cli State) error {
	ticker := time.NewTicker(10 * time.Second)
	defer ticker.Stop()
	previous := proto.VpnStatus_Connected
	statusFailures := 0
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-ticker.C:
			status, err := vpnStatus(ctx, cli)
			if ctx.Err() != nil {
				return nil
			}
			if err != nil {
				log.Printf("failed to get VPN status: %s", err)
				if s.recover {
					if !isTransientVPNError(err) {
						return fmt.Errorf("VPN status is not recoverable: %w", err)
					}
					statusFailures++
					if statusFailures >= maxVPNStatusFailures {
						return fmt.Errorf("%w after %d consecutive failures: %v", errVPNStatusUnavailable, statusFailures, err)
					}
				}
				continue
			}
			statusFailures = 0
			if status == previous {
				continue
			}
			previous = status
			switch status {
			case proto.VpnStatus_Disconnected:
				log.Println("VPN disconnected")
				if s.recover {
					return errVPNDisconnected
				}
			case proto.VpnStatus_Connected:
				log.Println("VPN connected")
			default:
				log.Printf("VPN status: %s", status)
			}
		}
	}
}
