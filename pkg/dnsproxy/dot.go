package dnsproxy

import (
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"log"
	"net"
	"sync"
	"time"

	"github.com/miekg/dns"
)

const (
	// Listen on every IPv4 address because startup.sh DNATs physical-interface
	// DNS traffic to the container's eth0 address. Feilian's DNS socket does
	// not accept the loopback return path used by REDIRECT.
	listenAddress = "0.0.0.0:1053"
	queryTimeout  = 5 * time.Second
)

type upstream struct {
	address    string
	serverName string
}

var dotUpstreams = []upstream{
	{address: "223.5.5.5:853", serverName: "223.5.5.5"},
	{address: "8.8.8.8:853", serverName: "8.8.8.8"},
}

// Server forwards plain DNS received from the container's redirected port 53
// traffic to a DNS-over-TLS upstream. It deliberately has no plaintext
// fallback. The VPN client's local DNS is kept separate because it owns the
// enterprise split-DNS behavior used by 3proxy.
type Server struct {
	ctx   context.Context
	udp   *dns.Server
	tcp   *dns.Server
	dot   *client
	close sync.Once
}

type client struct {
	mu        sync.Mutex
	conn      *dns.Conn
	client    *dns.Client
	upstreams []upstream
	current   int
	connIndex int
}

// Start starts the IPv4 UDP and TCP listeners used by the iptables redirect.
func Start(ctx context.Context) (*Server, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	udpAddr, err := net.ResolveUDPAddr("udp4", listenAddress)
	if err != nil {
		return nil, fmt.Errorf("resolve DNS proxy address: %w", err)
	}
	udpConn, err := net.ListenUDP("udp4", udpAddr)
	if err != nil {
		return nil, fmt.Errorf("listen for redirected UDP DNS: %w", err)
	}
	tcpConn, err := net.Listen("tcp4", listenAddress)
	if err != nil {
		_ = udpConn.Close()
		return nil, fmt.Errorf("listen for redirected TCP DNS: %w", err)
	}

	server := &Server{ctx: ctx, dot: newClient()}
	server.udp = &dns.Server{
		PacketConn: udpConn,
		Handler:    dns.HandlerFunc(server.serveDNS),
	}
	server.tcp = &dns.Server{
		Listener:     tcpConn,
		Handler:      dns.HandlerFunc(server.serveDNS),
		ReadTimeout:  queryTimeout,
		WriteTimeout: queryTimeout,
	}
	go server.serve(server.udp)
	go server.serve(server.tcp)
	go func() {
		<-ctx.Done()
		_ = server.Close()
	}()
	return server, nil
}

func newClient() *client {
	return newClientWithUpstreams(dotUpstreams)
}

func newClientFor(address, serverName string) *client {
	return newClientWithUpstreams([]upstream{{address: address, serverName: serverName}})
}

func newClientWithUpstreams(upstreams []upstream) *client {
	return &client{client: &dns.Client{
		Net:     "tcp-tls",
		Timeout: queryTimeout,
		Dialer:  &net.Dialer{Timeout: queryTimeout},
		TLSConfig: &tls.Config{
			MinVersion: tls.VersionTLS12,
		},
	}, upstreams: append([]upstream(nil), upstreams...), connIndex: -1}
}

func (s *Server) serve(server *dns.Server) {
	if err := server.ActivateAndServe(); err != nil && s.ctx.Err() == nil {
		log.Printf("DNS proxy server stopped: %v", err)
	}
}

func (s *Server) serveDNS(writer dns.ResponseWriter, request *dns.Msg) {
	response, err := s.dot.exchange(s.ctx, request)
	if err != nil {
		if s.ctx.Err() == nil {
			log.Printf("DNS-over-TLS query failed: %v", err)
		}
		return
	}
	if err := writer.WriteMsg(response); err != nil && s.ctx.Err() == nil {
		log.Printf("DNS proxy response failed: %v", err)
	}
}

func (s *Server) Close() error {
	var first error
	s.close.Do(func() {
		if err := s.udp.Shutdown(); err != nil && !isServerClosed(err) {
			first = err
		}
		if s.udp.PacketConn != nil {
			_ = s.udp.PacketConn.Close()
		}
		if err := s.tcp.Shutdown(); err != nil && !isServerClosed(err) && first == nil {
			first = err
		}
		if s.tcp.Listener != nil {
			_ = s.tcp.Listener.Close()
		}
		s.dot.close()
	})
	return first
}

func isServerClosed(err error) bool {
	return errors.Is(err, net.ErrClosed) || err.Error() == "dns: server not started"
}

func (c *client) exchange(ctx context.Context, request *dns.Msg) (*dns.Msg, error) {
	if request == nil {
		return nil, errors.New("nil DNS message")
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	if len(c.upstreams) == 0 {
		return nil, errors.New("no DNS-over-TLS upstreams configured")
	}
	start := c.current % len(c.upstreams)
	attempts := len(c.upstreams)
	// A single upstream still needs one reconnect attempt after a broken
	// persistent connection. With multiple upstreams, the other endpoints
	// provide the failover path for this request.
	if attempts == 1 {
		attempts = 2
	}
	var lastErr error
	for attempt := 0; attempt < attempts; attempt++ {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		index := (start + attempt) % len(c.upstreams)
		endpoint := c.upstreams[index]
		if c.conn != nil && c.connIndex != index {
			_ = c.conn.Close()
			c.conn = nil
		}
		c.client.TLSConfig.ServerName = endpoint.serverName
		requestContext, cancel := context.WithTimeout(ctx, queryTimeout)
		if c.conn == nil {
			conn, err := c.client.DialContext(requestContext, endpoint.address)
			if err != nil {
				cancel()
				lastErr = fmt.Errorf("connect DNS-over-TLS upstream %s: %w", endpoint.address, err)
				c.current = (index + 1) % len(c.upstreams)
				continue
			}
			c.conn = conn
			c.connIndex = index
		}
		response, _, err := c.client.ExchangeWithConnContext(requestContext, request, c.conn)
		cancel()
		if err == nil {
			c.current = index
			return response, nil
		}
		_ = c.conn.Close()
		c.conn = nil
		c.connIndex = -1
		lastErr = fmt.Errorf("query DNS-over-TLS upstream %s: %w", endpoint.address, err)
		c.current = (index + 1) % len(c.upstreams)
	}
	return nil, lastErr
}

func (c *client) close() {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.conn != nil {
		_ = c.conn.Close()
		c.conn = nil
	}
	c.connIndex = -1
}
