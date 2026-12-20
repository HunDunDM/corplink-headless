package headless

import (
	"context"
	"errors"
	"strings"
	"testing"
	"testing/synctest"
	"time"

	"github.com/overvenus/corplink-headless/pkg/proto"
	"google.golang.org/grpc"
)

type vpnConnectionStub struct {
	State
	status  func(int) (*proto.VpnStatusResponse, error)
	checked int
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

func (s *vpnConnectionStub) GetVpnStatus(context.Context, *proto.EmptyRequest, ...grpc.CallOption) (*proto.VpnStatusResponse, error) {
	s.checked++
	return s.status(s.checked)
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
				client := &vpnConnectionStub{status: func(check int) (*proto.VpnStatusResponse, error) {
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

func TestGetVpnStatusMissingData(t *testing.T) {
	client := &vpnConnectionStub{status: func(int) (*proto.VpnStatusResponse, error) {
		return &proto.VpnStatusResponse{}, nil
	}}
	connected, err := GetVpnStatus(t.Context(), client)
	if connected || err == nil || !strings.Contains(err.Error(), "no VPN status data") {
		t.Fatalf("GetVpnStatus() = %t, %v, expected a missing status error", connected, err)
	}
}
