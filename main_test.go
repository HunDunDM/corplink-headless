package main

import (
	"context"
	"errors"
	"testing"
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
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := exitCode(tc.err); got != tc.want {
				t.Fatalf("exitCode(%v) = %d, wanted %d", tc.err, got, tc.want)
			}
		})
	}
}
