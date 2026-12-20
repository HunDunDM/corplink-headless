package main

import (
	"context"
	"errors"
	"testing"

	"github.com/overvenus/corplink-headless/pkg/headless"
)

func TestExitCode(t *testing.T) {
	for _, tc := range []struct {
		name string
		err  error
		want int
	}{
		{name: "success", want: 0},
		{name: "canceled", err: context.Canceled, want: 0},
		{name: "permanent", err: errors.New("login rejected"), want: 1},
		{name: "temporary", err: headless.MarkTemporary(errors.New("temporary outage")), want: 75},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := exitCode(tc.err); got != tc.want {
				t.Fatalf("exitCode(%v) = %d, wanted %d", tc.err, got, tc.want)
			}
		})
	}
}
