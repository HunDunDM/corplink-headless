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

type testTerminal struct {
	net.Conn
	decoder *json.Decoder
}

func attachTerminal(t *testing.T, ctx context.Context, session *startSession) *testTerminal {
	t.Helper()
	server, terminal := net.Pipe()
	if err := terminal.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
		t.Fatal(err)
	}
	go session.serve(ctx, server)
	return &testTerminal{terminal, json.NewDecoder(terminal)}
}

func (term *testTerminal) read(t *testing.T) startUpdate {
	t.Helper()
	var update startUpdate
	if err := term.decoder.Decode(&update); err != nil {
		t.Fatal(err)
	}
	return update
}

func TestStartupPromptReattach(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		ctx, cancel := context.WithCancel(t.Context())
		defer cancel()
		session := &startSession{changed: make(chan struct{})}
		replies := make(chan string, 1)
		go func() {
			code, _ := session.ReadCode(ctx, "Enter code")
			replies <- code
		}()
		synctest.Wait()
		first := attachTerminal(t, ctx, session)
		prompt := first.read(t)
		if prompt.Phase != startEnterCode || prompt.ID == 0 {
			t.Fatalf("prompt = %+v", prompt)
		}
		second := attachTerminal(t, ctx, session)
		if update := second.read(t); update.Phase != startFailed || !strings.Contains(update.Message, "Another make start") {
			t.Fatalf("second terminal: %+v", update)
		}
		second.Close()
		first.Close()
		synctest.Wait()
		term := attachTerminal(t, ctx, session)
		defer term.Close()
		if got := term.read(t); got != prompt {
			t.Fatalf("resumed with %+v, want %+v", got, prompt)
		}
		encoder := json.NewEncoder(term)
		for _, reply := range []startReply{{prompt.ID - 1, "111111"}, {prompt.ID, " 012345 "}} {
			if err := encoder.Encode(reply); err != nil {
				t.Fatal(err)
			}
		}
		if update := term.read(t); update.Phase != startProgress || update.ID <= prompt.ID {
			t.Fatalf("after reply: %+v", update)
		}
		if got := <-replies; got != "012345" {
			t.Fatalf("accepted wrong reply %q", got)
		}
	})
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

func TestManualReconnectWithSavedLogin(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		session := &startSession{changed: make(chan struct{}), reconnect: make(chan struct{}, 1)}
		ctx, cancel := context.WithCancel(WithInteraction(t.Context(), session))
		defer cancel()
		stub := &savedLoginStub{}
		connected := true
		var statusError error
		stub.status = func(ctx context.Context, _ int) (*proto.VpnStatusResponse, error) {
			md, _ := metadata.FromOutgoingContext(ctx)
			if tokens := md.Get("corplink-token"); len(tokens) != 1 || tokens[0] != "fixture" {
				return nil, errors.New("missing credentials")
			}
			if statusError != nil {
				return nil, statusError
			}
			state := proto.VpnStatus_Disconnected
			if connected || stub.connects == 2 {
				state = proto.VpnStatus_Connected
			}
			return &proto.VpnStatusResponse{Data: &proto.VpnStatusInfo{Status: state}}, nil
		}
		client := &Client{CorpLinkClient: stub, token: Token{CorplinkToken: "fixture"}}
		done := make(chan error, 1)
		go func() { done <- client.Run(ctx) }()
		synctest.Wait()
		follow := func(want startPhase) {
			t.Helper()
			term := attachTerminal(t, ctx, session)
			defer term.Close()
			for {
				update := term.read(t)
				if update.Phase == startProgress {
					continue
				}
				if update.Phase != want {
					t.Fatalf("got %+v, want %s", update, want)
				}
				break
			}
			synctest.Wait()
		}
		follow(startConnected)
		statusError = errors.New("unavailable")
		follow(startFailed)
		statusError = nil
		connected = false
		before := stub.checked
		time.Sleep(11 * time.Second)
		synctest.Wait()
		if stub.checked <= before || stub.connects != 1 {
			t.Fatalf("checks=%d connects=%d", stub.checked, stub.connects)
		}
		follow(startConnected)
		if stub.matches != 2 || stub.connects != 2 {
			t.Fatalf("matches=%d connects=%d", stub.matches, stub.connects)
		}
		cancel()
		if err := <-done; err != nil || stub.disconnects != 1 {
			t.Fatalf("disconnects=%d err=%v", stub.disconnects, err)
		}
	})
}
