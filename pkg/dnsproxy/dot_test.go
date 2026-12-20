package dnsproxy

import (
	"context"
	"crypto/rand"
	"crypto/rsa"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"math/big"
	"net"
	"os/exec"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/miekg/dns"
)

// Every DoT upstream needs a physical bypass before fixroute switches to utun.
func TestPhysicalRoutesForDoT(t *testing.T) {
	cmd := exec.Command("bash", "-c", `
        ip() { if [[ "$3" == replace ]]; then echo "$*"; fi; }
        CORPLINK_PHYSICAL_DEFAULT="default via 192.0.2.1 dev eth0"
        source ../../scripts/fixroute.sh || exit 1
        protected_routes() { :; }
        ensure_physical_routes
    `)
	output, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("fixroute: %v: %s", err, output)
	}
	for _, endpoint := range dotUpstreams {
		host, _, err := net.SplitHostPort(endpoint.address)
		if err != nil {
			t.Fatal(err)
		}
		if !strings.Contains(string(output), "route replace "+host+" via 192.0.2.1 dev eth0\n") {
			t.Errorf("missing physical route to %s", host)
		}
	}
}

func startTestDoTServer(t *testing.T, handler dns.Handler) (string, *x509.CertPool) {
	t.Helper()
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	certificate := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "dns.test"},
		DNSNames:              []string{"dns.test"},
		NotBefore:             time.Now().Add(-time.Minute),
		NotAfter:              time.Now().Add(time.Hour),
		BasicConstraintsValid: true,
		IsCA:                  true,
		KeyUsage:              x509.KeyUsageKeyEncipherment | x509.KeyUsageDigitalSignature,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, certificate, certificate, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	root, err := x509.ParseCertificate(der)
	if err != nil {
		t.Fatal(err)
	}
	cert := tls.Certificate{
		Certificate: [][]byte{der},
		PrivateKey:  key,
	}
	listener, err := tls.Listen("tcp4", "127.0.0.1:0", &tls.Config{Certificates: []tls.Certificate{cert}})
	if err != nil {
		t.Fatal(err)
	}
	server := &dns.Server{Listener: listener, Handler: handler}
	go func() { _ = server.ActivateAndServe() }()
	t.Cleanup(func() {
		_ = server.Shutdown()
		_ = listener.Close()
	})
	pool := x509.NewCertPool()
	pool.AddCert(root)
	return listener.Addr().String(), pool
}

func newClientFor(address, serverName string) *client {
	return newClientWithUpstreams([]upstream{{address: address, serverName: serverName}})
}

func TestNewClientUsesDNSOverTLS(t *testing.T) {
	client := newClient()
	if client.client.Net != "tcp-tls" {
		t.Fatalf("client.Net = %q, want tcp-tls", client.client.Net)
	}
	if client.client.Timeout != queryTimeout || client.client.Dialer == nil || client.client.Dialer.Timeout != queryTimeout {
		t.Fatalf("client timeouts are not %s", queryTimeout)
	}
	if client.client.TLSConfig == nil || client.client.TLSConfig.MinVersion != tls.VersionTLS12 {
		t.Fatalf("unexpected TLS configuration: %#v", client.client.TLSConfig)
	}
	if len(client.upstreams) != 2 || client.upstreams[0] != (upstream{address: "223.5.5.5:853", serverName: "223.5.5.5"}) ||
		client.upstreams[1] != (upstream{address: "8.8.8.8:853", serverName: "8.8.8.8"}) {
		t.Fatalf("unexpected DoT upstreams: %#v", client.upstreams)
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

func TestClientExchangeForwardsDNSOverTLS(t *testing.T) {
	address, roots := startTestDoTServer(t, dns.HandlerFunc(func(writer dns.ResponseWriter, request *dns.Msg) {
		response := new(dns.Msg)
		response.SetReply(request)
		record, err := dns.NewRR("example.test. 60 IN A 192.0.2.1")
		if err != nil {
			t.Errorf("create test record: %v", err)
			return
		}
		response.Answer = []dns.RR{record}
		if err := writer.WriteMsg(response); err != nil {
			t.Errorf("write test response: %v", err)
		}
	}))
	client := newClientFor(address, "dns.test")
	client.client.TLSConfig.RootCAs = roots
	request := new(dns.Msg)
	request.SetQuestion("example.test.", dns.TypeA)
	response, err := client.exchange(t.Context(), request)
	if err != nil {
		t.Fatalf("exchange() error = %v", err)
	}
	var record *dns.A
	if len(response.Answer) == 1 {
		record, _ = response.Answer[0].(*dns.A)
	}
	if record == nil || !record.A.Equal(net.ParseIP("192.0.2.1")) {
		t.Fatalf("unexpected response = %v", response)
	}
}

func TestClientReconnectsAfterUpstreamDisconnect(t *testing.T) {
	var requests atomic.Int32
	address, roots := startTestDoTServer(t, dns.HandlerFunc(func(writer dns.ResponseWriter, request *dns.Msg) {
		if requests.Add(1) == 1 {
			writer.Hijack()
			_ = writer.Close()
			return
		}
		response := new(dns.Msg)
		response.SetReply(request)
		if err := writer.WriteMsg(response); err != nil {
			t.Errorf("write test response: %v", err)
		}
	}))
	client := newClientFor(address, "dns.test")
	client.client.TLSConfig.RootCAs = roots
	request := new(dns.Msg)
	request.SetQuestion("example.test.", dns.TypeA)
	if _, err := client.exchange(t.Context(), request); err != nil {
		t.Fatalf("exchange() error = %v", err)
	}
	if got := requests.Load(); got != 2 {
		t.Fatalf("upstream requests = %d, want 2", got)
	}
}

func TestClientFallsBackToNextUpstream(t *testing.T) {
	firstRequests := atomic.Int32{}
	firstAddress, _ := startTestDoTServer(t, dns.HandlerFunc(func(writer dns.ResponseWriter, request *dns.Msg) {
		firstRequests.Add(1)
		writer.Hijack()
		_ = writer.Close()
	}))
	secondRequests := atomic.Int32{}
	secondAddress, _ := startTestDoTServer(t, dns.HandlerFunc(func(writer dns.ResponseWriter, request *dns.Msg) {
		secondRequests.Add(1)
		response := new(dns.Msg)
		response.SetReply(request)
		if err := writer.WriteMsg(response); err != nil {
			t.Errorf("write test response: %v", err)
		}
	}))
	client := newClientWithUpstreams([]upstream{
		{address: firstAddress, serverName: "dns.test"},
		{address: secondAddress, serverName: "dns.test"},
	})
	client.client.TLSConfig.InsecureSkipVerify = true //nolint:gosec // test servers use ephemeral certificates
	request := new(dns.Msg)
	request.SetQuestion("example.test.", dns.TypeA)
	if _, err := client.exchange(t.Context(), request); err != nil {
		t.Fatalf("exchange() error = %v", err)
	}
	conn := client.conn
	if _, err := client.exchange(t.Context(), request); err != nil {
		t.Fatalf("second exchange failed: %v", err)
	}
	if conn == nil || client.conn != conn || firstRequests.Load() != 1 || secondRequests.Load() != 2 {
		t.Fatalf("expected reuse of the fallback connection, requests = %d and %d", firstRequests.Load(), secondRequests.Load())
	}
}
