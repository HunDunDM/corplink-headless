package headless

import (
	"context"
	"errors"
	"log"
	"time"
)

var errReconnectVPN = errors.New("reconnect VPN")

type waitExit struct {
	reconnect <-chan struct{}
}

func WaitExit() Step {
	return &waitExit{}
}

func (s *waitExit) Execute(ctx context.Context, cli State) error {
	ticker := time.NewTicker(10 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return nil
		case <-s.reconnect:
			return errReconnectVPN
		case <-ticker.C:
			connected, err := GetVpnStatus(ctx, cli)
			if ctx.Err() != nil {
				return nil
			}
			if err != nil {
				log.Printf("failed to get VPN status: %s", err)
			}
			if !connected {
				log.Println("VPN disconnected")
			}
		}
	}
}
