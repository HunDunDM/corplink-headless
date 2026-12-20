package dnsproxy

import (
	"context"
	"crypto/tls"
	"testing"

	"github.com/miekg/dns"
)

func TestNewClientUsesDNSOverTLS(t *testing.T) {
	client := newClient().client
	if client.Net != "tcp-tls" {
		t.Fatalf("client.Net = %q, want tcp-tls", client.Net)
	}
	if client.Timeout != queryTimeout || client.Dialer == nil || client.Dialer.Timeout != queryTimeout {
		t.Fatalf("client timeouts are not %s", queryTimeout)
	}
	if client.TLSConfig == nil || client.TLSConfig.MinVersion != tls.VersionTLS12 ||
		client.TLSConfig.ServerName != upstreamServerName {
		t.Fatalf("unexpected TLS configuration: %#v", client.TLSConfig)
	}
}

func TestClientRejectsInvalidRequestsBeforeDialing(t *testing.T) {
	client := newClient()
	if _, err := client.exchange(context.Background(), nil); err == nil {
		t.Fatal("nil DNS message unexpectedly succeeded")
	}

	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := client.exchange(ctx, new(dns.Msg)); err == nil {
		t.Fatal("canceled DNS request unexpectedly succeeded")
	}
}
