package headless

import (
	"context"
	"errors"
	"fmt"
	"log"
	"strings"
	"time"

	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/status"
)

var vpnRecoveryDelays = [...]time.Duration{
	5 * time.Second,
	10 * time.Second,
	20 * time.Second,
	40 * time.Second,
	60 * time.Second,
}

type temporaryError struct{ cause error }

func (e temporaryError) Error() string { return e.cause.Error() }
func (e temporaryError) Unwrap() error { return e.cause }

func markTemporary(err error) error {
	if err == nil {
		return nil
	}
	return temporaryError{cause: err}
}

// MarkTemporary marks an error as retryable by the process supervisor.
func MarkTemporary(err error) error {
	return markTemporary(err)
}

func IsTemporary(err error) bool {
	var temporary temporaryError
	return errors.As(err, &temporary)
}

func isTransientVPNError(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return true
	}
	switch status.Code(err) {
	case codes.DeadlineExceeded, codes.Unavailable:
		return true
	default:
		message := err.Error()
		return strings.Contains(message, "20210032") || strings.Contains(message, "VPN connection timed out")
	}
}

func recoverVPN(ctx context.Context, cli State) error {
	var lastErr error
	for attempt := 0; attempt <= len(vpnRecoveryDelays); attempt++ {
		if attempt > 0 {
			delay := vpnRecoveryDelays[attempt-1]
			log.Printf("VPN recovery attempt %d/%d in %s", attempt+1, len(vpnRecoveryDelays)+1, delay)
			if err := waitForPoll(ctx, delay); err != nil {
				return err
			}
		}

		err := Connect().Execute(ctx, cli)
		if err == nil {
			log.Print("VPN recovery succeeded")
			return nil
		}
		if ctx.Err() != nil {
			return ctx.Err()
		}
		lastErr = err
		if !isTransientVPNError(err) {
			return fmt.Errorf("VPN recovery stopped: %w", err)
		}
		log.Printf("VPN recovery attempt %d/%d failed: %s", attempt+1, len(vpnRecoveryDelays)+1, err)
	}
	return markTemporary(fmt.Errorf("VPN recovery failed after %d attempts: %w", len(vpnRecoveryDelays)+1, lastErr))
}
