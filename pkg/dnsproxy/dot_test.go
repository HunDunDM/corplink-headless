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
	"sync/atomic"
	"testing"
	"time"

	"github.com/miekg/dns"
)

func startTestDoTServer(t *testing.T, handler dns.Handler) (string, *x509.CertPool) {
	t.Helper()
	key, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	certificate := &x509.Certificate{
		SerialNumber: big.NewInt(1),
		Subject:      pkix.Name{CommonName: "dns.test"},
		DNSNames:     []string{"dns.test"},
		NotBefore:    time.Now().Add(-time.Minute),
		NotAfter:     time.Now().Add(time.Hour),
		KeyUsage:     x509.KeyUsageKeyEncipherment | x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	der, err := x509.CreateCertificate(rand.Reader, certificate, certificate, &key.PublicKey, key)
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
	pool.AddCert(certificate)
	return listener.Addr().String(), pool
}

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
