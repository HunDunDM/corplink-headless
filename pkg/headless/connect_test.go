package headless

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/overvenus/corplink-headless/pkg/proto"
	"google.golang.org/grpc"
)

type vpnConnectionStub struct {
	State
	status  func(context.Context, int) (*proto.VpnStatusResponse, error)
	checked int
}

type mfaConnectionStub struct {
	vpnConnectionStub
	connects int
	verified bool
}

func (s *mfaConnectionStub) ConnectVpn(context.Context, *proto.ConnectVpnRequest, ...grpc.CallOption) (*proto.CodeResponse, error) {
	s.connects++
	if s.connects == 1 {
		return &proto.CodeResponse{Code: 3002}, nil
	}
	if !s.verified {
		return nil, errors.New("ConnectVpn retried before verification succeeded")
	}
	return &proto.CodeResponse{}, nil
}

func (*mfaConnectionStub) Url(path string, queries map[string]string) (string, error) {
	if path == "/api/mfa/type" && queries["mfa_scene"] != "vpn" {
		return "", errors.New("VPN MFA query is missing its scene")
	}
	return path, nil
}

func (s *mfaConnectionStub) Http(_ context.Context, req *proto.HttpRequest, _ ...grpc.CallOption) (*proto.HttpResponse, error) {
	switch req.GetUrl() {
	case "/api/mfa/type":
		return &proto.HttpResponse{Data: `{"code":0,"data":{"types":["otp"]}}`}, nil
	case "/api/mfa/code/verify":
		var body map[string]string
		if err := json.Unmarshal([]byte(req.GetData()), &body); err != nil {
			return nil, err
		}
		if req.GetMethod() != "POST" || body["mfa_scene"] != "vpn" || body["code_type"] != "otp" {
			return nil, errors.New("incorrect VPN verification request")
		}
		if body["code"] != "012345" {
			return &proto.HttpResponse{Data: `{"code":1005}`}, nil
		}
		s.verified = true
		return &proto.HttpResponse{Data: `{"code":0}`}, nil
	default:
		return nil, fmt.Errorf("unexpected MFA endpoint %q", req.GetUrl())
	}
}

func (*vpnConnectionStub) GetVpnList(context.Context, *proto.EmptyRequest, ...grpc.CallOption) (*proto.VpnListResponse, error) {
	return &proto.VpnListResponse{}, nil
}

func (*vpnConnectionStub) ConnectVpn(context.Context, *proto.ConnectVpnRequest, ...grpc.CallOption) (*proto.CodeResponse, error) {
	return &proto.CodeResponse{}, nil
}

func (*vpnConnectionStub) GetVPNServerID() int       { return -1 }
func (*vpnConnectionStub) GetVPNMode() proto.VpnMode { return proto.VpnMode_Split }
func (*vpnConnectionStub) GetCompanyCode() string    { return "example" }

func (s *vpnConnectionStub) GetVpnStatus(ctx context.Context, _ *proto.EmptyRequest, _ ...grpc.CallOption) (*proto.VpnStatusResponse, error) {
	s.checked++
	return s.status(ctx, s.checked)
}

func TestInitialVPNConnection(t *testing.T) {
	rpcError := errors.New("RPC failed")
	for _, tc := range []struct {
		name      string
		checks    int
		connectAt int
		failAt    int
		wantError string
	}{
		{name: "connected on the third check", checks: 3, connectAt: 3},
		{name: "exhausted checks", checks: 60, wantError: "timed out after 60 status checks"},
		{name: "RPC failure", checks: 2, failAt: 2, wantError: "failed to get VPN status"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				client := &vpnConnectionStub{status: func(_ context.Context, check int) (*proto.VpnStatusResponse, error) {
					if check == tc.failAt {
						return nil, rpcError
					}
					status := proto.VpnStatus_Connecting
					if check == tc.connectAt {
						status = proto.VpnStatus_Connected
					}
					return &proto.VpnStatusResponse{Data: &proto.VpnStatusInfo{Status: status}}, nil
				}}
				start := time.Now()
				err := Connect().Execute(t.Context(), client)
				if tc.wantError == "" && err != nil {
					t.Fatalf("Execute() error = %v", err)
				}
				if tc.wantError != "" && (err == nil || !strings.Contains(err.Error(), tc.wantError)) {
					t.Fatalf("Execute() error = %v, wanted %q", err, tc.wantError)
				}
				if tc.failAt != 0 && !errors.Is(err, rpcError) {
					t.Fatalf("Execute() error does not wrap %v: %v", rpcError, err)
				}
				if client.checked != tc.checks {
					t.Errorf("checks = %d, wanted %d", client.checked, tc.checks)
				}
				if elapsed := time.Since(start); elapsed != time.Duration(tc.checks-1)*time.Second {
					t.Errorf("elapsed time = %s, wanted %d seconds", elapsed, tc.checks-1)
				}
			})
		})
	}
}

func TestConnectSkipsConfiguredMFAWhenNotRequired(t *testing.T) {
	t.Setenv("MFA_METHOD", "push")
	// This server accepts ConnectVpn directly and has no MFA endpoints.
	client := &vpnConnectionStub{status: func(context.Context, int) (*proto.VpnStatusResponse, error) {
		return &proto.VpnStatusResponse{Data: &proto.VpnStatusInfo{Status: proto.VpnStatus_Connected}}, nil
	}}
	ui := &scriptedMFA{}
	if err := Connect().Execute(WithInteraction(t.Context(), ui), client); err != nil {
		t.Fatal(err)
	}
	if client.checked != 1 || len(ui.prompts) != 0 || len(ui.notices) != 0 {
		t.Fatalf("status checks = %d, prompts = %v, notices = %v", client.checked, ui.prompts, ui.notices)
	}
}

func TestConnectVPNWithVerification(t *testing.T) {
	t.Setenv("MFA_METHOD", "otp")
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithTimeout(t.Context(), 10*time.Second)
		defer cancel()
		server, terminal := net.Pipe()
		defer server.Close()
		defer terminal.Close()
		if err := terminal.SetDeadline(time.Now().Add(10 * time.Second)); err != nil {
			t.Fatal(err)
		}

		client := &mfaConnectionStub{vpnConnectionStub: vpnConnectionStub{
			status: func(context.Context, int) (*proto.VpnStatusResponse, error) {
				return &proto.VpnStatusResponse{Data: &proto.VpnStatusInfo{Status: proto.VpnStatus_Connected}}, nil
			},
		}}
		done := make(chan error, 1)
		go func() {
			done <- runWithTerminal(ctx, server, func(ctx context.Context) error {
				return Connect().Execute(ctx, client)
			})
		}()

		decoder, encoder := json.NewDecoder(terminal), json.NewEncoder(terminal)
		for _, code := range []string{"000000", "012345"} {
			var update startUpdate
			for update.Phase != startEnterCode {
				if err := decoder.Decode(&update); err != nil {
					t.Fatalf("waiting for verification prompt: %v", err)
				}
			}
			if err := encoder.Encode(startReply{ID: update.ID, Value: code}); err != nil {
				t.Fatal(err)
			}
		}
		var update startUpdate
		if err := decoder.Decode(&update); err != nil || update.Phase != startProgress {
			t.Fatalf("verification result = %+v, err = %v", update, err)
		}
		if err := <-done; err != nil {
			t.Fatal(err)
		}
		if !client.verified || client.connects != 2 || client.checked != 1 {
			t.Fatalf("verified = %t, connection attempts = %d, status checks = %d", client.verified, client.connects, client.checked)
		}
	})
}

func TestInitialVPNConnectionStatusDeadline(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		client := &vpnConnectionStub{status: func(ctx context.Context, _ int) (*proto.VpnStatusResponse, error) {
			<-ctx.Done()
			return nil, ctx.Err()
		}}
		start := time.Now()
		err := Connect().Execute(t.Context(), client)
		if !errors.Is(err, context.DeadlineExceeded) {
			t.Fatalf("Execute() error = %v, wanted deadline exceeded", err)
		}
		if elapsed := time.Since(start); elapsed != time.Minute {
			t.Errorf("elapsed time = %s, wanted 1 minute", elapsed)
		}
	})
}

func TestWaitExitLogsStatusChanges(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		var output strings.Builder
		defer log.SetOutput(log.Writer())
		log.SetOutput(&output)
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		states := []proto.VpnStatus{
			proto.VpnStatus_Reasserting, proto.VpnStatus_Connecting,
			proto.VpnStatus_Disconnecting, proto.VpnStatus_Disconnected,
			proto.VpnStatus_Disconnected, proto.VpnStatus_Connected,
		}
		client := &vpnConnectionStub{status: func(_ context.Context, check int) (*proto.VpnStatusResponse, error) {
			if check == 1 {
				return nil, errors.New("RPC failed")
			}
			if check > len(states)+1 {
				cancel()
				return nil, ctx.Err()
			}
			return &proto.VpnStatusResponse{Data: &proto.VpnStatusInfo{Status: states[check-2]}}, nil
		}}
		if err := WaitExit().Execute(ctx, client); err != nil {
			t.Fatal(err)
		}
		for _, message := range []string{"failed to get VPN status", "Reasserting", "Connecting", "Disconnecting", "VPN disconnected", "VPN connected"} {
			if strings.Count(output.String(), message) != 1 {
				t.Errorf("expected one %q in %q", message, output.String())
			}
		}
	})
}

func TestWaitExitCancelsStatusPoll(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		started := make(chan struct{})
		go func() {
			<-started
			cancel()
		}()
		client := &vpnConnectionStub{status: func(ctx context.Context, _ int) (*proto.VpnStatusResponse, error) {
			close(started)
			<-ctx.Done()
			return nil, ctx.Err()
		}}
		if err := WaitExit().Execute(ctx, client); err != nil {
			t.Fatalf("Execute() error = %v", err)
		}
		if client.checked != 1 {
			t.Errorf("checks = %d, wanted 1", client.checked)
		}
	})
}

func TestGetVpnStatusMissingData(t *testing.T) {
	client := &vpnConnectionStub{status: func(context.Context, int) (*proto.VpnStatusResponse, error) {
		return &proto.VpnStatusResponse{}, nil
	}}
	connected, err := GetVpnStatus(t.Context(), client)
	if connected || err == nil || !strings.Contains(err.Error(), "no VPN status data") {
		t.Fatalf("GetVpnStatus() = %t, %v, expected a missing status error", connected, err)
	}
}

type rejectedVPNList struct{ vpnConnectionStub }

func (*rejectedVPNList) GetVpnList(context.Context, *proto.EmptyRequest, ...grpc.CallOption) (*proto.VpnListResponse, error) {
	return &proto.VpnListResponse{Code: 403, Message: "sensitive"}, nil
}

func TestVPNListRejection(t *testing.T) {
	err := Connect().Execute(t.Context(), &rejectedVPNList{})
	if err == nil || !strings.Contains(err.Error(), "403") || strings.Contains(err.Error(), "sensitive") {
		t.Fatalf("unexpected list failure: %v", err)
	}
}
