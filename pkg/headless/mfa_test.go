package headless

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"slices"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/overvenus/corplink-headless/pkg/proto"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

type scriptedMFA struct {
	Interaction
	inputs  []string
	prompts []string
	notices []string
}

func (ui *scriptedMFA) Notify(msg string)   { ui.notices = append(ui.notices, msg) }
func (*scriptedMFA) RequireTerminal() error { return nil }
func (ui *scriptedMFA) ReadCode(_ context.Context, prompt string) (string, error) {
	ui.prompts = append(ui.prompts, prompt)
	if len(ui.inputs) == 0 {
		return "", errors.New("unexpected verification prompt")
	}
	code := ui.inputs[0]
	ui.inputs = ui.inputs[1:]
	return code, nil
}

type mfaHTTPStub struct {
	mfaConnectionStub
	methods string
	method  string
	sends   int
	codes   []string
	verify  *proto.HttpResponse
}

func (s *mfaHTTPStub) Http(_ context.Context, req *proto.HttpRequest, _ ...grpc.CallOption) (*proto.HttpResponse, error) {
	if req.Url == "/api/mfa/type" && req.Method == "GET" {
		return &proto.HttpResponse{Data: s.methods}, nil
	}
	var body map[string]string
	if err := json.Unmarshal([]byte(req.Data), &body); err != nil {
		return nil, err
	}
	if req.Method != "POST" || body["code_type"] != s.method || body["mfa_scene"] != "vpn" {
		return nil, errors.New("wrong MFA method or scene")
	}
	switch req.Url {
	case "/api/mfa/code/send":
		s.sends++
		return &proto.HttpResponse{}, nil
	case "/api/mfa/code/verify":
		s.codes = append(s.codes, body["code"])
		if s.verify != nil {
			return s.verify, nil
		}
		return &proto.HttpResponse{}, nil
	default:
		return nil, fmt.Errorf("unexpected MFA endpoint %q", req.Url)
	}
}

func TestMFAMethodsAndCodeFormat(t *testing.T) {
	for _, tc := range []struct {
		name, methods, method string
		sends                 int
	}{
		{"direct OTP", `{"types":["otp"],"vpn_types":["email"]}`, "otp", 0},
		{"configured SMS", `{"types":["otp","mobile"]}`, "mobile", 1},
		{"configured OTP", `{"types":["mobile","otp"]}`, "otp", 0},
		{"wrapped email", `{"code":0,"data":{"types":["email"]}}`, "email", 1},
		{"direct SMS", `{"types":["mobile"]}`, "mobile", 1},
		{"legacy list", `{"code":0,"data":{"vpn_types":["otp"]}}`, "otp", 0},
		{"legacy single", `{"vpn_type":"otp"}`, "otp", 0},
	} {
		t.Run(tc.name, func(t *testing.T) {
			t.Setenv("MFA_METHOD", tc.method)
			cli := &mfaHTTPStub{methods: tc.methods, method: tc.method}
			// Invalid entries must not use up attempts. A resend during the
			// cooldown must not trigger a second send or be submitted as a code.
			ui := &scriptedMFA{inputs: []string{"", "12345", "1234567", "12 345", "12345a", "１２３４５６", "resend", " 012345 "}}
			if err := completeMFA(WithInteraction(t.Context(), ui), cli); err != nil {
				t.Fatal(err)
			}
			if cli.sends != tc.sends || !slices.Equal(cli.codes, []string{"012345"}) {
				t.Fatalf("sends = %d, submitted codes = %v", cli.sends, cli.codes)
			}
			if !strings.Contains(ui.prompts[1], "six digits") {
				t.Fatalf("missing format hint: %q", ui.prompts[1])
			}
		})
	}
}

func TestMFADefaultAndUnsupportedMethod(t *testing.T) {
	t.Setenv("MFA_METHOD", "otp")
	if err := os.Unsetenv("MFA_METHOD"); err != nil {
		t.Fatal(err)
	}
	cli := &mfaHTTPStub{methods: `{"types":["mobile","otp"]}`, method: "otp"}
	ui := &scriptedMFA{inputs: []string{"012345"}}
	if err := completeMFA(WithInteraction(t.Context(), ui), cli); err != nil {
		t.Fatal(err)
	}
	if len(ui.prompts) != 1 || cli.sends != 0 || !slices.Equal(cli.codes, []string{"012345"}) {
		t.Fatalf("prompts = %v, sends = %d, codes = %v", ui.prompts, cli.sends, cli.codes)
	}

	cli = &mfaHTTPStub{methods: `{"types":["mobile"]}`, method: "mobile"}
	ui = &scriptedMFA{}
	err := completeMFA(WithInteraction(t.Context(), ui), cli)
	if err == nil || !strings.Contains(err.Error(), "MFA_METHOD=otp") || !strings.Contains(err.Error(), "mobile") ||
		cli.sends != 0 || len(ui.prompts) != 0 {
		t.Fatalf("unexpected fallback: error = %v, sends = %d, prompts = %v", err, cli.sends, ui.prompts)
	}
}

func TestMFARejections(t *testing.T) {
	for _, tc := range []struct {
		name     string
		code     mfaRejection
		outer    bool
		attempts int
		message  string
	}{
		{"wrong code", 1005, false, 3, "incorrect verification code"},
		{"wrong code in RPC response", 1005, true, 3, "incorrect verification code"},
		{"attempt limit", 3025, false, 1, "attempt limit reached"},
		{"attempt limit in RPC response", 3025, true, 1, "attempt limit reached"},
		{"expired login", 101, false, 1, "login expired"},
		{"denied", 403, false, 1, "not authorized"},
		{"unknown", 9876, false, 1, "9876"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			reply := &proto.HttpResponse{Data: fmt.Sprintf(`{"code":%d,"message":"sensitive"}`, tc.code)}
			if tc.outer {
				reply = &proto.HttpResponse{Code: int32(tc.code), Message: "sensitive", Data: `{"code":0}`}
			}
			cli := &mfaHTTPStub{method: "otp", verify: reply}
			ui := &scriptedMFA{inputs: []string{"654321", "654321", "654321"}}
			err := verifyCode(t.Context(), cli, ui, "otp")
			if !errors.Is(err, tc.code) || !strings.Contains(err.Error(), tc.message) ||
				strings.Contains(err.Error(), "sensitive") || strings.Contains(err.Error(), "654321") {
				t.Fatalf("unexpected rejection: %v", err)
			}
			if len(cli.codes) != tc.attempts || len(ui.prompts) != tc.attempts {
				t.Fatalf("submitted %d codes, prompted %d times", len(cli.codes), len(ui.prompts))
			}
		})
	}
}

func TestMFAInvalidMethods(t *testing.T) {
	t.Setenv("MFA_METHOD", "otp")
	for _, data := range []string{"", "{}", `{"code":0}`, `{"types":[]}`, `{"types":["unknown"]}`, `{"code":0,"data":{"types":"otp"}}`} {
		cli := &mfaHTTPStub{methods: data}
		ui := &scriptedMFA{}
		if err := completeMFA(WithInteraction(t.Context(), ui), cli); err == nil || len(ui.prompts) != 0 || cli.sends != 0 {
			t.Errorf("expected failure before prompting or sending for %q, got %v", data, err)
		}
	}
}

func TestMFAInvalidVerificationResponse(t *testing.T) {
	for _, data := range []string{"not JSON", "null", "[]", `{"code":null}`, `{"code":"1005"}`} {
		cli := &mfaHTTPStub{method: "otp", verify: &proto.HttpResponse{Data: data}}
		ui := &scriptedMFA{inputs: []string{"012345"}}
		if err := verifyCode(t.Context(), cli, ui, "otp"); err == nil || len(ui.prompts) != 1 {
			t.Errorf("expected immediate failure for %q, got %v", data, err)
		}
	}
}

type pushStub struct {
	mfaHTTPStub
	events            []int32
	startErr, recvErr error
	calls             int
}

type pushStream struct {
	grpc.ServerStreamingClient[proto.CodeResponse]
	ctx  context.Context
	stub *pushStub
}

func (s *pushStub) SendPushConfirm(ctx context.Context, req *proto.PushConfirmRequest, _ ...grpc.CallOption) (grpc.ServerStreamingClient[proto.CodeResponse], error) {
	s.calls++
	if req.Scene != "vpn" || s.calls > 1 {
		return nil, errors.New("unexpected push request")
	}
	if s.startErr != nil {
		return nil, s.startErr
	}
	return &pushStream{ctx: ctx, stub: s}, nil
}

func (s *pushStream) Recv() (*proto.CodeResponse, error) {
	if len(s.stub.events) == 0 {
		if s.stub.recvErr != nil {
			return nil, s.stub.recvErr
		}
		<-s.ctx.Done()
		return nil, s.ctx.Err()
	}
	event := s.stub.events[0]
	s.stub.events = s.stub.events[1:]
	return &proto.CodeResponse{Code: event}, nil
}

func TestMFAPush(t *testing.T) {
	t.Setenv("MFA_METHOD", "push")
	unsupported := status.Error(codes.Unimplemented, "sensitive")
	for _, tc := range []struct {
		name              string
		events            []int32
		startErr, recvErr error
		wantError         string
	}{
		{name: "approved", events: []int32{0, 1}},
		{name: "declined", events: []int32{0, 2}, wantError: "declined"},
		{name: "expired", events: []int32{3}, wantError: "expired"},
		{name: "unknown", events: []int32{77}, wantError: "status 77"},
		{name: "unsupported at start", startErr: unsupported, wantError: "Unimplemented"},
		{name: "unsupported on receive", recvErr: unsupported, wantError: "Unimplemented"},
		{name: "unavailable", recvErr: status.Error(codes.Unavailable, "sensitive"), wantError: "Unavailable"},
		{name: "blocked", events: []int32{0}, wantError: "did not complete"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				cli := &pushStub{events: tc.events, startErr: tc.startErr, recvErr: tc.recvErr}
				cli.methods, cli.method = `{"types":["push","otp"]}`, "otp"
				ui := &scriptedMFA{}
				start := time.Now()
				err := completeMFA(WithInteraction(t.Context(), ui), cli)
				if (err == nil) != (tc.wantError == "") ||
					(err != nil && (!strings.Contains(err.Error(), tc.wantError) || strings.Contains(err.Error(), "sensitive"))) {
					t.Fatalf("error = %v, want %q", err, tc.wantError)
				}
				if cli.calls != 1 || len(cli.codes) != 0 || len(ui.prompts) != 0 || len(cli.events) != 0 {
					t.Fatalf("push requests = %d, codes = %v, unread events = %v", cli.calls, cli.codes, cli.events)
				}
				if slices.Contains(tc.events, 0) && !strings.Contains(strings.Join(ui.notices, " "), "Approve") {
					t.Fatalf("missing approval notice: %v", ui.notices)
				}
				if tc.name == "blocked" && (!errors.Is(err, context.DeadlineExceeded) || time.Since(start) != 2*time.Minute) {
					t.Fatalf("push ended after %v: %v", time.Since(start), err)
				}
			})
		})
	}
}

type delayedResend struct{ scriptedMFA }

func (ui *delayedResend) ReadCode(ctx context.Context, prompt string) (string, error) {
	if len(ui.prompts) == 0 {
		time.Sleep(time.Minute)
	}
	return ui.scriptedMFA.ReadCode(ctx, prompt)
}

func TestMFAResendResetsCooldown(t *testing.T) {
	t.Setenv("MFA_METHOD", "email")
	synctest.Test(t, func(t *testing.T) {
		cli := &mfaHTTPStub{methods: `{"types":["email"]}`, method: "email"}
		ui := &delayedResend{scriptedMFA{inputs: []string{"resend", "resend", "012345"}}}
		if err := completeMFA(WithInteraction(t.Context(), ui), cli); err != nil {
			t.Fatal(err)
		}
		if cli.sends != 2 || !slices.Equal(cli.codes, []string{"012345"}) ||
			len(ui.prompts) != 3 || !strings.Contains(ui.prompts[2], "resend in") {
			t.Fatalf("sends = %d, codes = %v, prompts = %v", cli.sends, cli.codes, ui.prompts)
		}
	})
}

func TestBackgroundMFASkipsCodeDelivery(t *testing.T) {
	cli := &mfaHTTPStub{methods: `{"types":["mobile"]}`, method: "mobile"}
	err := completeMFA(WithInteraction(t.Context(), &startSession{}), cli)
	if err == nil || !strings.Contains(err.Error(), "make destroy") || cli.sends != 0 {
		t.Fatalf("background verification sent %d codes: %v", cli.sends, err)
	}
}

type unansweredMFA struct{ scriptedMFA }

func (*unansweredMFA) ReadCode(ctx context.Context, _ string) (string, error) {
	<-ctx.Done()
	return "", ctx.Err()
}

func TestMFAResponseDeadline(t *testing.T) {
	t.Setenv("MFA_METHOD", "mobile")
	synctest.Test(t, func(t *testing.T) {
		cli := &mfaHTTPStub{methods: `{"types":["mobile"]}`, method: "mobile"}
		start := time.Now()
		err := completeMFA(WithInteraction(t.Context(), &unansweredMFA{}), cli)
		if err == nil || !strings.Contains(err.Error(), "timed out") || cli.sends != 1 || time.Since(start) != mfaTimeout {
			t.Fatalf("after %v, sends = %d: %v", time.Since(start), cli.sends, err)
		}
	})
}
