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
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

type vpnConnectionStub struct {
	State
	status  func(context.Context, int) (*proto.VpnStatusResponse, error)
	checked int
}

type mfaConnectionStub struct {
	vpnConnectionStub
	connects              int
	lists                 int
	verified              bool
	postVerificationCodes []int32
}

func (s *mfaConnectionStub) ConnectVpn(context.Context, *proto.ConnectVpnRequest, ...grpc.CallOption) (*proto.CodeResponse, error) {
	s.connects++
	if s.connects == 1 {
		return &proto.CodeResponse{Code: 3002}, nil
	}
	if !s.verified {
		return nil, errors.New("ConnectVpn retried before verification succeeded")
	}
	if index := s.connects - 2; index < len(s.postVerificationCodes) {
		return &proto.CodeResponse{Code: s.postVerificationCodes[index]}, nil
	}
	return &proto.CodeResponse{}, nil
}

func (*mfaConnectionStub) Url(path string, queries map[string]string) (string, error) {
	if path == "/api/mfa/type" && queries["mfa_scene"] != "vpn" {
		return "", errors.New("VPN MFA query is missing its scene")
	}
	return path, nil
}

func (s *mfaConnectionStub) GetVpnList(context.Context, *proto.EmptyRequest, ...grpc.CallOption) (*proto.VpnListResponse, error) {
	s.lists++
	return &proto.VpnListResponse{}, nil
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
		name          string
		checks        int
		connectAt     int
		failAt        int
		wantError     string
		wantTransient bool
	}{
		{name: "connected on the third check", checks: 3, connectAt: 3},
		{name: "exhausted checks", checks: 60, wantTransient: true, wantError: "timed out after 60 status checks"},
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
				if isTransientVPNError(err) != tc.wantTransient {
					t.Fatalf("unexpected retry classification for %v", err)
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
		defer func() { _ = server.Close() }()
		defer func() { _ = terminal.Close() }()
		if err := terminal.SetDeadline(time.Now().Add(10 * time.Second)); err != nil {
			t.Fatal(err)
		}

		client := &mfaConnectionStub{vpnConnectionStub: vpnConnectionStub{
			status: func(context.Context, int) (*proto.VpnStatusResponse, error) {
				return &proto.VpnStatusResponse{Data: &proto.VpnStatusInfo{Status: proto.VpnStatus_Connected}}, nil
			},
		}, postVerificationCodes: []int32{vpnListNotReady}}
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
		if !client.verified || client.connects != 3 || client.lists != 2 || client.checked != 1 {
			t.Fatalf("verified = %t, connection attempts = %d, list queries = %d, status checks = %d", client.verified, client.connects, client.lists, client.checked)
		}
	})
}

type connectRetryStub struct {
	vpnConnectionStub
	connectCodes []int32
	connects     int
	lists        int
	started      chan struct{}
}

func (s *connectRetryStub) GetVpnList(context.Context, *proto.EmptyRequest, ...grpc.CallOption) (*proto.VpnListResponse, error) {
	s.lists++
	return &proto.VpnListResponse{}, nil
}

func (s *connectRetryStub) ConnectVpn(context.Context, *proto.ConnectVpnRequest, ...grpc.CallOption) (*proto.CodeResponse, error) {
	if s.started != nil {
		close(s.started)
		s.started = nil
	}
	code := int32(0)
	if s.connects < len(s.connectCodes) {
		code = s.connectCodes[s.connects]
	}
	s.connects++
	return &proto.CodeResponse{Code: code}, nil
}

func connectedImmediately(_ context.Context, _ int) (*proto.VpnStatusResponse, error) {
	return &proto.VpnStatusResponse{Data: &proto.VpnStatusInfo{Status: proto.VpnStatus_Connected}}, nil
}

func TestConnectVPNRetriesWhenVPNListIsNotReady(t *testing.T) {
	for _, tc := range []struct {
		name          string
		codes         []int32
		wantErr       string
		wantCalls     int
		wantLists     int
		wantTransient bool
		wantWait      time.Duration
	}{
		{name: "ready after two retries", codes: []int32{vpnListNotReady, vpnListNotReady, 0}, wantCalls: 3, wantLists: 3, wantWait: 10 * time.Second},
		{name: "exhausted", codes: []int32{vpnListNotReady, vpnListNotReady, vpnListNotReady, vpnListNotReady, vpnListNotReady}, wantErr: "ConnectVpn rejected (20210032)", wantTransient: true, wantCalls: 5, wantLists: 5, wantWait: 30 * time.Second},
		{name: "non transient rejection", codes: []int32{21021000}, wantErr: "ConnectVpn rejected (21021000)", wantCalls: 1, wantLists: 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				client := &connectRetryStub{connectCodes: tc.codes}
				client.status = connectedImmediately
				start := time.Now()
				err := Connect().Execute(t.Context(), client)
				if tc.wantErr == "" && err != nil {
					t.Fatalf("Execute() error = %v", err)
				}
				if tc.wantErr != "" && (err == nil || !strings.Contains(err.Error(), tc.wantErr)) {
					t.Fatalf("Execute() error = %v, wanted %q", err, tc.wantErr)
				}
				if isTransientVPNError(err) != tc.wantTransient {
					t.Fatalf("unexpected retry classification for %v", err)
				}
				if client.connects != tc.wantCalls || client.lists != tc.wantLists {
					t.Fatalf("connects=%d lists=%d, wanted connects=%d lists=%d", client.connects, client.lists, tc.wantCalls, tc.wantLists)
				}
				if elapsed := time.Since(start); elapsed != tc.wantWait {
					t.Errorf("elapsed time = %s, wanted %s", elapsed, tc.wantWait)
				}
			})
		})
	}
}

func TestConnectVPNRetryStopsWhenContextIsCanceled(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		started := make(chan struct{})
		client := &connectRetryStub{connectCodes: []int32{vpnListNotReady}, started: started}
		go func() {
			<-started
			cancel()
		}()
		done := make(chan error, 1)
		go func() {
			done <- (&connectState{}).connectVPNWithRetry(ctx, client)
		}()
		synctest.Wait()
		if err := <-done; !errors.Is(err, context.Canceled) || client.connects != 1 {
			t.Fatalf("err=%v connects=%d", err, client.connects)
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

type vpnListStub struct {
	savedLoginStub
	calls     int
	failures  []codes.Code
	replyCode int32
}

func (s *vpnListStub) GetVpnList(context.Context, *proto.EmptyRequest, ...grpc.CallOption) (*proto.VpnListResponse, error) {
	s.calls++
	if s.calls <= len(s.failures) && s.failures[s.calls-1] != codes.OK {
		return nil, status.Error(s.failures[s.calls-1], "sensitive")
	}
	return &proto.VpnListResponse{Code: s.replyCode, Message: "sensitive"}, nil
}

func TestVPNListRetries(t *testing.T) {
	for _, tc := range []struct {
		name     string
		failures []codes.Code
		wantCode codes.Code
		calls    int
		wait     time.Duration
	}{
		{"ready", nil, codes.OK, 1, 0},
		{"one timeout", []codes.Code{codes.DeadlineExceeded}, codes.OK, 2, 2 * time.Second},
		{"two timeouts", []codes.Code{codes.DeadlineExceeded, codes.DeadlineExceeded}, codes.OK, 3, 6 * time.Second},
		{"unavailable", []codes.Code{codes.Unavailable}, codes.OK, 2, 2 * time.Second},
		{"exhausted", []codes.Code{codes.DeadlineExceeded, codes.DeadlineExceeded, codes.DeadlineExceeded}, codes.DeadlineExceeded, 3, 6 * time.Second},
		{"permission denied", []codes.Code{codes.PermissionDenied}, codes.PermissionDenied, 1, 0},
		{"lost credentials", []codes.Code{codes.Unavailable, codes.Unauthenticated}, codes.Unauthenticated, 2, 2 * time.Second},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				var output strings.Builder
				defer log.SetOutput(log.Writer())
				log.SetOutput(&output)
				cli := &vpnListStub{failures: tc.failures}
				start := time.Now()
				loggedIn, err := (&loginState{}).probeLogin(t.Context(), cli)
				if status.Code(err) != tc.wantCode || loggedIn != (tc.wantCode == codes.OK) ||
					cli.calls != tc.calls || time.Since(start) != tc.wait {
					t.Fatalf("loggedIn=%t err=%v calls=%d wait=%v", loggedIn, err, cli.calls, time.Since(start))
				}
				if strings.Contains(fmt.Sprint(err, output.String()), "sensitive") ||
					strings.Count(output.String(), "retrying in") != tc.calls-1 {
					t.Fatalf("unexpected diagnostics: %v %q", err, output.String())
				}
				for i, delay := range []string{"2s", "4s"}[:tc.calls-1] {
					if !strings.Contains(output.String(), tc.failures[i].String()+", retrying in "+delay) {
						t.Errorf("missing retry details in %q", output.String())
					}
				}
			})
		})
	}
}

func TestVPNListCancelDuringBackoff(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		cli := &vpnListStub{failures: []codes.Code{codes.Unavailable}}
		done := make(chan error, 1)
		go func() {
			_, err := getVPNList(ctx, cli)
			done <- err
		}()
		synctest.Wait()
		start := time.Now()
		cancel()
		if err := <-done; !errors.Is(err, context.Canceled) || cli.calls != 1 || time.Since(start) != 0 {
			t.Fatalf("err=%v calls=%d delay=%v", err, cli.calls, time.Since(start))
		}
	})
}

func TestSavedLoginRecoversFromVPNListFailures(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(WithInteraction(t.Context(), &startSession{}))
		defer cancel()
		// Both the login probe and the pre-connect query need one retry.
		stub := &vpnListStub{failures: []codes.Code{codes.DeadlineExceeded, codes.OK, codes.Unavailable}}
		stub.status = func(context.Context, int) (*proto.VpnStatusResponse, error) {
			return &proto.VpnStatusResponse{Data: &proto.VpnStatusInfo{Status: proto.VpnStatus_Connected}}, nil
		}
		client := &Client{CorpLinkClient: stub}
		done := make(chan error, 1)
		go func() { done <- client.Run(ctx) }()
		time.Sleep(5 * time.Second)
		synctest.Wait()
		if stub.matches != 1 || stub.calls != 4 || stub.connects != 1 || stub.checked != 1 {
			t.Fatalf("matches=%d lists=%d connects=%d checks=%d", stub.matches, stub.calls, stub.connects, stub.checked)
		}
		cancel()
		if err := <-done; err != nil || stub.disconnects != 1 {
			t.Fatalf("disconnects=%d err=%v", stub.disconnects, err)
		}
	})
}

func TestVPNListRejection(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		cli := &vpnListStub{replyCode: 101}
		if loggedIn, err := (&loginState{}).probeLogin(t.Context(), cli); loggedIn || err != nil || cli.calls != 1 {
			t.Fatalf("loggedIn=%t err=%v calls=%d", loggedIn, err, cli.calls)
		}
		cli = &vpnListStub{replyCode: 403}
		err := Connect().Execute(t.Context(), cli)
		if err == nil || !strings.Contains(err.Error(), "403") || strings.Contains(err.Error(), "sensitive") ||
			cli.calls != 1 || cli.connects != 0 {
			t.Fatalf("list failure: %v calls=%d connects=%d", err, cli.calls, cli.connects)
		}
	})
}

type transientRecoveryStub struct {
	vpnConnectionStub
	connects     int
	connectError bool
}

func (*transientRecoveryStub) GetVpnList(context.Context, *proto.EmptyRequest, ...grpc.CallOption) (*proto.VpnListResponse, error) {
	return &proto.VpnListResponse{}, nil
}

func (s *transientRecoveryStub) ConnectVpn(context.Context, *proto.ConnectVpnRequest, ...grpc.CallOption) (*proto.CodeResponse, error) {
	s.connects++
	if s.connectError {
		return nil, status.Error(codes.Unavailable, "temporary service outage")
	}
	if s.connects < 3 {
		return nil, status.Error(codes.Unavailable, "temporary service outage")
	}
	return &proto.CodeResponse{}, nil
}

func TestVPNRecoveryRetriesTransientConnectErrors(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		client := &transientRecoveryStub{}
		client.status = connectedImmediately
		start := time.Now()
		if err := recoverVPN(t.Context(), client); err != nil {
			t.Fatal(err)
		}
		if client.connects != 3 || time.Since(start) != 15*time.Second {
			t.Fatalf("connects=%d elapsed=%s", client.connects, time.Since(start))
		}
	})
}

func TestVPNRecoveryStopsAtAttemptLimit(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		client := &transientRecoveryStub{connectError: true}
		client.status = connectedImmediately
		start := time.Now()
		err := recoverVPN(t.Context(), client)
		if !IsTemporary(err) || !strings.Contains(err.Error(), "failed after 6 attempts") {
			t.Fatalf("recoverVPN() error = %v", err)
		}
		if client.connects != 6 || time.Since(start) != 135*time.Second {
			t.Fatalf("connects=%d elapsed=%s", client.connects, time.Since(start))
		}
	})
}

func TestVPNRecoveryDoesNotRetryPermanentErrors(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		client := &connectRetryStub{connectCodes: []int32{21021000}}
		client.status = connectedImmediately
		start := time.Now()
		err := recoverVPN(t.Context(), client)
		if IsTemporary(err) || !errors.Is(err, vpnRejection(21021000)) {
			t.Fatalf("recoverVPN() error = %v", err)
		}
		if client.connects != 1 || time.Since(start) != 0 {
			t.Fatalf("connects=%d elapsed=%s", client.connects, time.Since(start))
		}
	})
}

func TestTransientVPNError(t *testing.T) {
	for _, tc := range []struct {
		err  error
		want bool
	}{
		{fmt.Errorf("wrapped: %w", vpnRejection(vpnListNotReady)), true},
		{fmt.Errorf("wrapped: %w", errVPNConnectTimeout), true},
		{fmt.Errorf("wrapped: %w", context.DeadlineExceeded), true},
		{rpcFailure{status.Error(codes.DeadlineExceeded, "timeout")}, true},
		{rpcFailure{status.Error(codes.Unavailable, "offline")}, true},
		{context.Canceled, false},
		{errors.New("VPN connection timed out"), false},
		{errors.New("ConnectVpn rejected (20210032)"), false},
		{vpnRejection(202100320), false},
		{mfaRejection(vpnListNotReady), false},
	} {
		if got := isTransientVPNError(tc.err); got != tc.want {
			t.Errorf("isTransientVPNError(%T %v) = %t, want %t", tc.err, tc.err, got, tc.want)
		}
	}
}

func TestClientClassifiesVPNListOutageByPhase(t *testing.T) {
	for _, tc := range []struct {
		name      string
		failures  []codes.Code
		temporary bool
	}{
		{"login probe", []codes.Code{codes.Unavailable, codes.Unavailable, codes.Unavailable}, false},
		{"initial connection", []codes.Code{codes.OK, codes.Unavailable, codes.Unavailable, codes.Unavailable}, true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				stub := &vpnListStub{failures: tc.failures}
				client := &Client{CorpLinkClient: stub}
				err := client.Run(t.Context())
				if status.Code(err) != codes.Unavailable || IsTemporary(err) != tc.temporary || stub.calls != len(tc.failures) {
					t.Fatalf("error=%v temporary=%t calls=%d", err, IsTemporary(err), stub.calls)
				}
			})
		})
	}
}

func TestVPNRecoveryCancelsDuringBackoff(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		client := &transientRecoveryStub{connectError: true}
		done := make(chan error, 1)
		go func() { done <- recoverVPN(ctx, client) }()
		synctest.Wait()
		cancel()
		if err := <-done; !errors.Is(err, context.Canceled) || IsTemporary(err) || client.connects != 1 {
			t.Fatalf("error=%v connects=%d", err, client.connects)
		}
	})
}

func TestVPNRecoveryAfterConsecutiveStatusFailures(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		client := &vpnConnectionStub{status: func(_ context.Context, check int) (*proto.VpnStatusResponse, error) {
			if check == 3 {
				return &proto.VpnStatusResponse{Data: &proto.VpnStatusInfo{Status: proto.VpnStatus_Connected}}, nil
			}
			return &proto.VpnStatusResponse{Code: vpnListNotReady}, nil
		}}
		start := time.Now()
		err := waitExitAndRecover().Execute(t.Context(), client)
		if !errors.Is(err, errVPNStatusUnavailable) || client.checked != 6 || time.Since(start) != time.Minute {
			t.Fatalf("error=%v checks=%d elapsed=%s", err, client.checked, time.Since(start))
		}
	})
}

func TestVPNRecoveryStopsOnPermanentStatusError(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		client := &vpnConnectionStub{status: func(context.Context, int) (*proto.VpnStatusResponse, error) {
			return nil, status.Error(codes.Unauthenticated, "saved login expired")
		}}
		err := waitExitAndRecover().Execute(t.Context(), client)
		if err == nil || !strings.Contains(err.Error(), "not recoverable") {
			t.Fatalf("waitExitAndRecover() error = %v", err)
		}
		if client.checked != 1 {
			t.Fatalf("status checks = %d, wanted 1", client.checked)
		}
	})
}
