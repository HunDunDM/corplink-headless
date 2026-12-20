package headless

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/overvenus/corplink-headless/pkg/proto"
	"google.golang.org/grpc"
	"google.golang.org/grpc/metadata"
)

func TestStartupPrompt(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		server, terminal := net.Pipe()
		defer func() { _ = server.Close() }()
		defer func() { _ = terminal.Close() }()
		ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
		defer cancel()
		done := make(chan error, 1)
		resume := make(chan struct{})
		go func() {
			done <- runWithTerminal(ctx, server, func(ctx context.Context) error {
				session := interactionFrom(ctx)
				code, err := session.ReadCode(ctx, "Enter code")
				if err != nil {
					return err
				}
				if code != "012345" {
					return errors.New("accepted wrong reply")
				}
				session.Connected()
				if session.RequireTerminal() == nil {
					return errors.New("terminal retained after login")
				}
				select {
				case <-resume:
				case <-ctx.Done():
				}
				return ctx.Err()
			})
		}()
		var update startUpdate
		decoder := json.NewDecoder(terminal)
		if err := decoder.Decode(&update); err != nil || update.Phase != startProgress {
			t.Fatalf("initial update = %+v, err = %v", update, err)
		}
		if err := decoder.Decode(&update); err != nil || update.Phase != startEnterCode || update.ID == 0 {
			t.Fatalf("prompt = %+v, err = %v", update, err)
		}
		encoder := json.NewEncoder(terminal)
		for _, reply := range []startReply{{update.ID - 1, "111111"}, {update.ID, " 012345 "}} {
			if err := encoder.Encode(reply); err != nil {
				t.Fatal(err)
			}
		}
		if err := decoder.Decode(&update); err != nil || update.Phase != startConnected {
			t.Fatalf("result = %+v, err = %v", update, err)
		}
		_ = terminal.Close()
		synctest.Wait()
		close(resume)
		if err := <-done; err != nil {
			t.Fatal(err)
		}
	})
}

func TestTerminalLossCancelsPendingSignIn(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		server, terminal := net.Pipe()
		defer func() { _ = terminal.Close() }()
		ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
		defer cancel()
		done := make(chan error, 1)
		go func() {
			done <- runWithTerminal(ctx, server, func(ctx context.Context) error {
				interactionFrom(ctx).Notify("Waiting for approval")
				<-ctx.Done()
				return ctx.Err()
			})
		}()
		decoder := json.NewDecoder(terminal)
		for range 2 {
			var update startUpdate
			if err := decoder.Decode(&update); err != nil || update.Phase != startProgress {
				t.Fatalf("update = %+v, err = %v", update, err)
			}
		}
		_ = terminal.Close()
		if err := <-done; !errors.Is(err, errTerminalLost) || ctx.Err() != nil {
			t.Fatalf("sign-in returned %v, parent error = %v", err, ctx.Err())
		}
	})
}

func TestOnlyFirstStartAcceptsTerminal(t *testing.T) {
	// Use a short relative path for the Unix socket even with a long TMPDIR.
	t.Chdir(t.TempDir())
	const path = "first/start.sock"
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	done := make(chan error, 1)
	go func() {
		done <- serveStart(ctx, path, func(ctx context.Context) error {
			ui := interactionFrom(ctx)
			if err := ui.RequireTerminal(); err != nil {
				return err
			}
			ui.Connected()
			return nil
		})
	}()
	conn, err := dialStart(ctx, path)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = conn.Close() }()
	if err := conn.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatal(err)
	}
	decoder := json.NewDecoder(conn)
	for _, phase := range []startPhase{startProgress, startConnected} {
		var update startUpdate
		if err := decoder.Decode(&update); err != nil || update.Phase != phase {
			t.Fatalf("want %s, got %+v, err = %v", phase, update, err)
		}
	}
	if err := <-done; err != nil {
		t.Fatal(err)
	}

	called := false
	err = serveStart(ctx, path, func(ctx context.Context) error {
		called = true
		return interactionFrom(ctx).RequireTerminal()
	})
	if !called || err == nil || !strings.Contains(err.Error(), "make destroy") {
		t.Fatalf("background start called = %t, err = %v", called, err)
	}
}

type savedLoginStub struct {
	vpnConnectionStub
	matches, connects, disconnects int
}

func (s *savedLoginStub) Http(_ context.Context, req *proto.HttpRequest, _ ...grpc.CallOption) (*proto.HttpResponse, error) {
	if req.Url != "https://corplink.volcengine.cn/api/match?language=en" {
		return nil, errors.New("unexpected request with saved login")
	}
	s.matches++
	return &proto.HttpResponse{Data: `{"data":{"domain":"https://example.org"}}`}, nil
}

func (*savedLoginStub) SetCompanyInfo(context.Context, *proto.CompanyInfoRequest, ...grpc.CallOption) (*proto.CodeResponse, error) {
	return &proto.CodeResponse{}, nil
}

func (s *savedLoginStub) ConnectVpn(context.Context, *proto.ConnectVpnRequest, ...grpc.CallOption) (*proto.CodeResponse, error) {
	s.connects++
	return &proto.CodeResponse{}, nil
}

func (s *savedLoginStub) DisconnectVpn(ctx context.Context, _ *proto.EmptyRequest, _ ...grpc.CallOption) (*proto.CodeResponse, error) {
	s.disconnects++
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	return &proto.CodeResponse{}, nil
}

func TestBackgroundStartWithSavedLogin(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(WithInteraction(t.Context(), &startSession{}))
		defer cancel()
		stub := &vpnListStub{}
		stub.status = func(ctx context.Context, check int) (*proto.VpnStatusResponse, error) {
			md, _ := metadata.FromOutgoingContext(ctx)
			if tokens := md.Get("corplink-token"); len(tokens) != 1 || tokens[0] != "fixture" {
				return nil, errors.New("missing credentials")
			}
			state := proto.VpnStatus_Connected
			if check == 2 {
				state = proto.VpnStatus_Disconnected
			}
			return &proto.VpnStatusResponse{Data: &proto.VpnStatusInfo{Status: state}}, nil
		}
		client := &Client{CorpLinkClient: stub, token: Token{CorplinkToken: "fixture"}}
		done := make(chan error, 1)
		go func() { done <- client.Run(ctx) }()
		time.Sleep(11 * time.Second)
		synctest.Wait()
		if stub.calls != 3 {
			t.Fatalf("expected a VPN list request for login, connection and reconnection, got %d", stub.calls)
		}
		if stub.checked != 3 || stub.matches != 1 || stub.connects != 2 {
			t.Fatalf("checks=%d matches=%d connects=%d", stub.checked, stub.matches, stub.connects)
		}
		cancel()
		if err := <-done; err != nil || stub.disconnects != 1 {
			t.Fatalf("disconnects=%d err=%v", stub.disconnects, err)
		}
	})
}

func TestBackgroundLoginDiagnostics(t *testing.T) {
	for _, tc := range []struct {
		code     int32
		message  string
		recreate bool
	}{
		{101, "saved login expired (101)", true},
		{vpnListNotReady, "VPN list is not ready (20210032)", false},
		{403, "GetVpnList code 403", false},
	} {
		stub := &vpnListStub{replyCode: tc.code}
		client := &Client{CorpLinkClient: stub}
		err := client.Run(WithInteraction(t.Context(), &startSession{}))
		if err == nil || !strings.Contains(err.Error(), tc.message) || strings.Contains(err.Error(), "sensitive") ||
			strings.Contains(err.Error(), "make destroy") != tc.recreate || IsTemporary(err) ||
			stub.calls != 1 || stub.connects != 0 || stub.matches != 1 {
			t.Fatalf("code=%d error=%v lists=%d connects=%d", tc.code, err, stub.calls, stub.connects)
		}
	}
}
