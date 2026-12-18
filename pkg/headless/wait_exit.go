package headless

import (
	"context"
	"log"
	"time"

	"github.com/overvenus/corplink-headless/pkg/proto"
)

type waitExit struct{}

func WaitExit() Step {
	return &waitExit{}
}

func (s *waitExit) Execute(ctx context.Context, cli State) error {
	ticker := time.NewTicker(10 * time.Second)
	defer ticker.Stop()
	previous := proto.VpnStatus_Connected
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
				continue
			}
			if status == previous {
				continue
			}
			previous = status
			switch status {
			case proto.VpnStatus_Disconnected:
				log.Println("VPN disconnected")
			case proto.VpnStatus_Connected:
				log.Println("VPN connected")
			default:
				log.Printf("VPN status: %s", status)
			}
		}
	}
}
