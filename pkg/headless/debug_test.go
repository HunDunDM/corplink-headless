package headless

import (
	"context"
	"log"
	"strings"
	"testing"

	"github.com/overvenus/corplink-headless/pkg/proto"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/status"
)

func TestRPCLogRedaction(t *testing.T) {
	var output strings.Builder
	defer log.SetOutput(log.Writer())
	log.SetOutput(&output)

	ctx := metadata.AppendToOutgoingContext(t.Context(), "corplink-token", "secret-token")
	req := &proto.HttpRequest{Url: "https://example.org/?token=secret-url", Data: "secret-code"}
	reply := &proto.HttpResponse{Data: "secret-response"}
	fail := func(context.Context, string, any, any, *grpc.ClientConn, ...grpc.CallOption) error {
		return status.Error(codes.PermissionDenied, "secret-error")
	}
	err := unaryClientLoggerInterceptor(ctx, "/server.CorpLink/Http", req, reply, nil, fail)
	line := output.String()
	if status.Code(err) != codes.PermissionDenied || !strings.Contains(line, "/server.CorpLink/Http") ||
		!strings.Contains(line, "PermissionDenied") || strings.Contains(line, "secret") {
		t.Fatalf("unexpected RPC diagnostic: %q", line)
	}
}
