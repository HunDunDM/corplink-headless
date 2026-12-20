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
	listenAddress      = "127.0.0.1:1053"
	upstreamAddress    = "223.5.5.5:853"
	upstreamServerName = "223.5.5.5"
	queryTimeout       = 5 * time.Second
)

// Server forwards plain DNS received from the container's redirected port 53
// traffic to a DNS-over-TLS upstream. It deliberately has no plaintext
// fallback.
type Server struct {
	ctx   context.Context
	udp   *dns.Server
	tcp   *dns.Server
	dot   *client
	close sync.Once
}

type client struct {
	mu       sync.Mutex
	conn     *dns.Conn
	client   *dns.Client
	upstream string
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
	return newClientFor(upstreamAddress, upstreamServerName)
}

func newClientFor(address, serverName string) *client {
	return &client{client: &dns.Client{
		Net:     "tcp-tls",
		Timeout: queryTimeout,
		Dialer:  &net.Dialer{Timeout: queryTimeout},
		TLSConfig: &tls.Config{
			MinVersion: tls.VersionTLS12,
			ServerName: serverName,
		},
	}, upstream: address}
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
	for attempt := 0; attempt < 2; attempt++ {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		requestContext, cancel := context.WithTimeout(ctx, queryTimeout)
		if c.conn == nil {
			conn, err := c.client.DialContext(requestContext, c.upstream)
			if err != nil {
				cancel()
				return nil, fmt.Errorf("connect DNS-over-TLS upstream: %w", err)
			}
			c.conn = conn
		}
		response, _, err := c.client.ExchangeWithConnContext(requestContext, request, c.conn)
		cancel()
		if err == nil {
			return response, nil
		}
		_ = c.conn.Close()
		c.conn = nil
		if attempt == 1 {
			return nil, err
		}
	}
	return nil, errors.New("DNS-over-TLS exchange failed")
}

func (c *client) close() {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.conn != nil {
		_ = c.conn.Close()
		c.conn = nil
	}
}
