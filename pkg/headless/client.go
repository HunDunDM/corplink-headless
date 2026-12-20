package headless

import (
	"context"
	"errors"
	"fmt"
	"net/url"
	"os"
	"strings"
	"time"

	"github.com/overvenus/corplink-headless/pkg/proto"
	"google.golang.org/grpc"
	"google.golang.org/grpc/credentials/insecure"
	"google.golang.org/grpc/metadata"
)

// CorplinkServerAddr is the address of the Corplink server.
// It seems to be hardcoded in the Corplink server.
const CorplinkServerAddr = "127.0.0.1:31055"

type Client struct {
	proto.CorpLinkClient
	conn          *grpc.ClientConn
	token         Token
	companyCode   string
	companyDomain *url.URL
	vpnServerID   int
	vpnMode       proto.VpnMode
}

func NewClient(
	addr string, companyCode string,
	vpnServerID int, vpnMode proto.VpnMode,
	token Token, debug bool,
) (*Client, error) {
	// create gRPC connection
	opts := []grpc.DialOption{
		grpc.WithTransportCredentials(insecure.NewCredentials()),
		grpc.WithChainUnaryInterceptor(withRPCTimeout),
	}
	if debug {
		opts = append(opts, grpc.WithChainUnaryInterceptor(unaryClientLoggerInterceptor))
	}
	conn, err := grpc.NewClient(addr, opts...)
	if err != nil {
		return nil, fmt.Errorf("failed to create gRPC connection: %w", err)
	}
	cli := proto.NewCorpLinkClient(conn)

	return &Client{
		CorpLinkClient: cli,
		conn:           conn,
		token:          token,
		companyCode:    companyCode,
		vpnServerID:    vpnServerID,
		vpnMode:        vpnMode,
	}, nil
}

func (c *Client) Close() error { return c.conn.Close() }

func withRPCTimeout(ctx context.Context, method string, req, reply any, cc *grpc.ClientConn, invoker grpc.UnaryInvoker, opts ...grpc.CallOption) error {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	return invoker(ctx, method, req, reply, cc, opts...)
}

func (c *Client) GetCompanyCode() string {
	return c.companyCode
}

func (c *Client) GetVPNServerID() int {
	return c.vpnServerID
}

func (c *Client) GetVPNMode() proto.VpnMode {
	return c.vpnMode
}

func (c *Client) SetCompanyDomain(companyDomain string) error {
	if c.companyDomain != nil {
		return errors.New("company domain already set")
	}
	baseUrl, err := url.Parse(companyDomain)
	if err != nil {
		return errors.New("invalid company domain")
	}
	q := baseUrl.Query()
	for k, v := range clientQuery() {
		q.Add(k, v)
	}
	baseUrl.RawQuery = q.Encode()
	c.companyDomain = baseUrl
	return nil
}

// clientQuery returns the query parameters the official client sends.
// corplink-service relays our HTTP requests and adds its own User-Agent,
// "CorpLink/<version> (linux; Linux <PRETTY_NAME>; en)", so these values must
// match the packages pinned in the Dockerfile and the running OS.
func clientQuery() map[string]string {
	return map[string]string{
		"app_version":  "3.3.20",
		"brand":        "",
		"build_number": "9329",
		"language":     "en",
		"model":        "",
		"os":           "Linux",
		"os_version":   osVersion(),
	}
}

// osVersion returns PRETTY_NAME from /etc/os-release without quotes.
func osVersion() string {
	data, err := os.ReadFile("/etc/os-release")
	if err != nil {
		return ""
	}
	for _, line := range strings.Split(string(data), "\n") {
		if v, ok := strings.CutPrefix(line, "PRETTY_NAME="); ok {
			return strings.Trim(strings.TrimSpace(v), `"`)
		}
	}
	return ""
}

func (c *Client) Url(path string, queries map[string]string) (string, error) {
	if c.companyDomain == nil {
		return "", fmt.Errorf("company domain is not set")
	}
	url := c.companyDomain.JoinPath(path)
	q := url.Query()
	for k, v := range queries {
		q.Add(k, v)
	}
	url.RawQuery = q.Encode()
	return url.String(), nil
}

func (c *Client) Run(ctx context.Context) error {
	md := metadata.New(map[string]string{
		"corplink-user":  c.token.CorplinkUser,
		"corplink-token": c.token.CorplinkToken,
	})
	ctx = metadata.NewOutgoingContext(ctx, md)
	ui := interactionFrom(ctx)

	if err := login(ctx, c); err != nil {
		if ctx.Err() != nil {
			return ctx.Err()
		}
		return fmt.Errorf("login failed: %w", err)
	}
	if ui != nil {
		ui.Notify("Connecting VPN…")
	}
	if err := connect(ctx, c); err != nil {
		if ctx.Err() == nil {
			if isTransientVPNError(err) {
				err = MarkTemporary(err)
			}
			return fmt.Errorf("failed to connect VPN: %w", err)
		}
	} else {
		if ui != nil {
			ui.Connected()
		}
		for {
			err := monitorVPN(ctx, c)
			if err == nil || ctx.Err() != nil {
				break
			}
			if !errors.Is(err, errVPNDisconnected) && !errors.Is(err, errVPNStatusUnavailable) {
				return fmt.Errorf("failed to monitor VPN: %w", err)
			}
			if err := recoverVPN(ctx, c); err != nil {
				return fmt.Errorf("failed to recover VPN: %w", err)
			}
		}
	}

	// Preserve RPC metadata and give disconnect its own deadline after shutdown starts.
	shutdownCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
	defer cancel()
	if err := disconnect(shutdownCtx, c); err != nil {
		return fmt.Errorf("failed to disconnect VPN: %w", err)
	}
	return nil
}

type State interface {
	proto.CorpLinkClient
	GetCompanyCode() string
	SetCompanyDomain(companyDomain string) error
	GetVPNServerID() int
	GetVPNMode() proto.VpnMode
	Url(path string, queries map[string]string) (string, error)
}

// callHTTP redacts transport errors. Each endpoint interprets its own response codes.
func callHTTP(ctx context.Context, cli State, operation string, req *proto.HttpRequest, opts ...grpc.CallOption) (*proto.HttpResponse, error) {
	resp, err := cli.Http(ctx, req, opts...)
	if err != nil {
		return nil, fmt.Errorf("%s failed: %w", operation, rpcFailure{err})
	}
	if resp == nil {
		return nil, fmt.Errorf("missing %s RPC response", operation)
	}
	return resp, nil
}

func waitForPoll(ctx context.Context, interval time.Duration) error {
	timer := time.NewTimer(interval)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-timer.C:
		return nil
	}
}
