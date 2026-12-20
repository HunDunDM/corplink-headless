package headless

import (
	"context"
	"fmt"
	"log"

	"github.com/overvenus/corplink-headless/pkg/proto"
)

func disconnect(ctx context.Context, cli State) error {
	connected, err := GetVpnStatus(ctx, cli)
	if err != nil {
		log.Printf("failed to get VPN status: %s", err)
	}
	if !connected {
		return nil
	}
	log.Println("disconnecting VPN ...")
	resp, err := cli.DisconnectVpn(ctx, &proto.EmptyRequest{})
	if err != nil {
		return fmt.Errorf("failed to disconnectVPN: %w", rpcFailure{err})
	}
	if resp.Code != 0 {
		return fmt.Errorf("DisconnectVpn rejected (%d)", resp.Code)
	}
	return nil
}
