package headless

import (
	"context"
	"errors"
	"net/url"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/overvenus/corplink-headless/pkg/proto"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

type loginPollStub struct {
	State
	calls   int
	request *proto.HttpRequest
	poll    func(context.Context, int) (*proto.HttpResponse, error)
}

func (*loginPollStub) Url(path string, _ map[string]string) (string, error) {
	return path, nil
}

func (s *loginPollStub) Http(ctx context.Context, req *proto.HttpRequest, _ ...grpc.CallOption) (*proto.HttpResponse, error) {
	s.calls++
	s.request = req
	return s.poll(ctx, s.calls)
}

type loginNotice struct {
	Interaction
	messages []string
}

func (n *loginNotice) Notify(message string) { n.messages = append(n.messages, message) }

func TestScanRequest(t *testing.T) {
	stub := &loginPollStub{poll: func(context.Context, int) (*proto.HttpResponse, error) {
		return &proto.HttpResponse{Data: `{"data":{"result":"pending"}}`}, nil
	}}
	client := &Client{CorpLinkClient: stub}
	if err := client.SetCompanyDomain("https://example.org"); err != nil {
		t.Fatal(err)
	}
	const token = "fixture+/="
	if _, err := (&loginState{}).checkLoginToken(t.Context(), client, token); err != nil {
		t.Fatal(err)
	}
	u, err := url.Parse(stub.request.GetUrl())
	if err != nil || stub.request.GetMethod() != "GET" || u.Path != "/api/login/token/check" ||
		u.Query().Get("login_scene") != "feilian" || u.Query().Get("token") != token {
		t.Fatal("unexpected QR status request")
	}
}

func TestScanPendingUntilConfirmed(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		responses := []*proto.HttpResponse{
			{Code: 1005},
			{Data: `{"code":1005,"message":"secret"}`},
			{Code: 1005, Data: `{"code":1005,"action":""}`},
			{Data: `{"code":1005,"data":{"result":"success"}}`},
			{Data: `{"data":{"result":"ensure"}}`},
			{Data: `{"data":{"result":"success"}}`},
		}
		cli := &loginPollStub{poll: func(_ context.Context, call int) (*proto.HttpResponse, error) {
			if call > len(responses) {
				t.Fatal("unexpected poll after confirmation")
			}
			return responses[call-1], nil
		}}
		notice := &loginNotice{}
		ctx := WithInteraction(t.Context(), notice)
		start := time.Now()
		err := (&loginState{}).waitForScan(ctx, cli, "token")
		if err != nil || cli.calls != len(responses) || len(notice.messages) != 1 {
			t.Fatalf("polls = %d, notices = %d, error = %v", cli.calls, len(notice.messages), err)
		}
		if elapsed := time.Since(start); elapsed != 10*time.Second {
			t.Fatalf("unexpected polling duration: %v", elapsed)
		}
	})
}

func TestScanPendingExpires(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		cli := &loginPollStub{poll: func(context.Context, int) (*proto.HttpResponse, error) {
			return &proto.HttpResponse{Data: `{"code":1005}`}, nil
		}}
		start := time.Now()
		err := (&loginState{}).waitForScan(t.Context(), cli, "token")
		if !errors.Is(err, errQRExpired) || time.Since(start) != qrLifetime {
			t.Fatalf("pending scan after %v: %v", time.Since(start), err)
		}
	})
}

func TestScanDeadline(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		cli := &loginPollStub{poll: func(ctx context.Context, _ int) (*proto.HttpResponse, error) {
			<-ctx.Done()
			return nil, ctx.Err()
		}}
		start := time.Now()
		err := (&loginState{}).waitForScan(t.Context(), cli, "token")
		if !errors.Is(err, errQRExpired) || time.Since(start) != qrLifetime {
			t.Fatalf("expired scan after %v: %v", time.Since(start), err)
		}
	})
}

func TestScanConfirmationUsesLoginDeadline(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		cli := &loginPollStub{poll: func(ctx context.Context, call int) (*proto.HttpResponse, error) {
			if call > 1 {
				<-ctx.Done()
				return nil, ctx.Err()
			}
			return &proto.HttpResponse{Data: `{"data":{"result":"ensure"}}`}, nil
		}}
		notice := &loginNotice{}
		ctx, cancel := context.WithTimeout(WithInteraction(t.Context(), notice), loginTimeout)
		defer cancel()
		start := time.Now()
		err := (&loginState{}).waitForScan(ctx, cli, "token")
		if !errors.Is(err, context.DeadlineExceeded) || time.Since(start) != loginTimeout || len(notice.messages) != 1 {
			t.Fatalf("confirmation after %v, notices %v: %v", time.Since(start), notice.messages, err)
		}
	})
}

func TestLoginPollFailures(t *testing.T) {
	for _, tc := range []struct {
		name  string
		resp  *proto.HttpResponse
		err   error
		calls int
	}{
		{"transient", nil, status.Error(codes.Unavailable, "secret"), maxPollFailures},
		{"invalid credentials", nil, status.Error(codes.Unauthenticated, "secret"), 1},
		{"RPC rejection", &proto.HttpResponse{Code: 1, Message: "secret"}, nil, 1},
		{"login rejection", &proto.HttpResponse{Data: `{"code":1,"message":"secret"}`}, nil, 1},
		{"alert in RPC error", &proto.HttpResponse{Code: 1005, Data: `{"action":"alert","message":"secret"}`}, nil, 1},
		{"alert in login error", &proto.HttpResponse{Data: `{"code":1005,"action":"alert","message":"secret"}`}, nil, 1},
		{"declined scan", &proto.HttpResponse{Data: `{"code":1005,"data":{"result":"rejected"}}`}, nil, 1},
		{"nested rejection", &proto.HttpResponse{Code: 1005, Data: `{"code":403,"message":"secret"}`}, nil, 1},
		{"invalid JSON", &proto.HttpResponse{Data: "secret"}, nil, 1},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				cli := &loginPollStub{poll: func(context.Context, int) (*proto.HttpResponse, error) { return tc.resp, tc.err }}
				err := (&loginState{}).waitForScan(t.Context(), cli, "token")
				if err == nil || cli.calls != tc.calls || strings.Contains(err.Error(), "secret") {
					t.Fatalf("after %d polls: %v", cli.calls, err)
				}
				if tc.err != nil && (!errors.Is(err, tc.err) || status.Code(err) != status.Code(tc.err)) {
					t.Fatalf("lost RPC cause: %v", err)
				}
			})
		})
	}
}

func TestLoginPollRecoversBetweenTransientFailures(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		cli := &loginPollStub{poll: func(_ context.Context, call int) (*proto.HttpResponse, error) {
			switch call {
			case 3:
				return &proto.HttpResponse{Data: `{"data":{"result":"pending"}}`}, nil
			case 6:
				return &proto.HttpResponse{Data: `{"data":{"result":"success"}}`}, nil
			default:
				return nil, status.Error(codes.Unavailable, "offline")
			}
		}}
		if err := (&loginState{}).waitForScan(t.Context(), cli, "token"); err != nil || cli.calls != 6 {
			t.Fatalf("after %d polls: %v", cli.calls, err)
		}
	})
}
