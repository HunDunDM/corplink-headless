package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"log"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/overvenus/corplink-headless/pkg/dnsproxy"
	"github.com/overvenus/corplink-headless/pkg/headless"
	"github.com/overvenus/corplink-headless/pkg/proto"
)

var (
	rpcConf     = flag.String("rpc-conf", "./rpc.conf", "Path to rpc.conf file")
	companyCode = flag.String("company-code", "", "Company code for using Corplink")
	vpnServerID = flag.Int("vpn-server-id", -1, "VPN server ID")
	vpnMode     = flag.String("vpn-mode", "split", "VPN server mode, split or full")
	debug       = flag.Bool("debug", false, "Log gRPC methods, status codes, and durations")
	serveStart  = flag.Bool("serve-start", false, "Expose the startup session inside the container")
	waitForVPN  = flag.Bool("wait-for-vpn", false, "Follow the container's startup session until VPN is connected")
)

func main() {
	flag.Parse()
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGHUP, syscall.SIGINT, syscall.SIGTERM, syscall.SIGQUIT)
	defer stop()

	if *waitForVPN {
		if err := headless.WaitForVPN(ctx); err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(1)
		}
		return
	}

	run := runClient
	if *serveStart {
		if _, err := dnsproxy.Start(ctx); err != nil {
			log.Printf("failed to start DNS-over-TLS proxy: %v", err)
			os.Exit(1)
		}
		run = func(ctx context.Context) error { return headless.ServeStart(ctx, runClient) }
	}
	err := run(ctx)
	if code := exitCode(err); code != 0 {
		log.Print(err)
		os.Exit(code)
	}
}

func exitCode(err error) int {
	if err == nil || errors.Is(err, context.Canceled) {
		return 0
	}
	if headless.IsTemporary(err) {
		return 75 // EX_TEMPFAIL
	}
	return 1
}

func runClient(ctx context.Context) error {
	code := *companyCode
	if code == "" {
		code = os.Getenv("COMPANY_CODE")
		if code == "" {
			return errors.New("company-code must not be empty")
		}
	}
	var vpnModePb proto.VpnMode
	switch *vpnMode {
	case "split":
		vpnModePb = proto.VpnMode_Split
	case "full":
		vpnModePb = proto.VpnMode_Full
	default:
		return fmt.Errorf("invalid vpn mode: %s", *vpnMode)
	}

	token, err := readRPCToken(ctx)
	if err != nil {
		return err
	}
	cli, err := headless.NewClient(headless.CorplinkServerAddr, code, *vpnServerID, vpnModePb, token, *debug)
	if err != nil {
		return err
	}
	defer func() { _ = cli.Close() }()
	return cli.Run(ctx)
}

func readRPCToken(ctx context.Context) (headless.Token, error) {
	if !*serveStart {
		return headless.NewToken(*rpcConf)
	}
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	ticker := time.NewTicker(time.Second)
	defer ticker.Stop()
	for {
		token, err := headless.NewToken(*rpcConf)
		if !errors.Is(err, os.ErrNotExist) && !errors.Is(err, headless.ErrIncompleteToken) {
			return token, err
		}
		select {
		case <-ctx.Done():
			return token, fmt.Errorf("waiting for RPC credentials: %w", ctx.Err())
		case <-ticker.C:
		}
	}
}
