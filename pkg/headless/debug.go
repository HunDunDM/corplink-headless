package headless

import (
	"context"
	"log"
	"time"

	"google.golang.org/grpc"
	"google.golang.org/grpc/status"
)

func unaryClientLoggerInterceptor(
	ctx context.Context,
	method string,
	req, reply any,
	cc *grpc.ClientConn,
	invoker grpc.UnaryInvoker,
	opts ...grpc.CallOption,
) error {
	start := time.Now()
	err := invoker(ctx, method, req, reply, cc, opts...)
	log.Printf("gRPC %s status=%s duration=%s", method, status.Code(err), time.Since(start))
	return err
}

// RPC descriptions can include request URLs, credentials or server data.
// Preserve the cause for retries and status checks without displaying it.
type rpcFailure struct{ cause error }

func (e rpcFailure) Error() string { return "gRPC status " + status.Code(e.cause).String() }
func (e rpcFailure) Unwrap() error { return e.cause }
