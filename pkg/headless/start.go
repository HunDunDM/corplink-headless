package headless

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"

	"golang.org/x/term"
)

const startSocket = "/run/corplink-headless/start.sock"

type startPhase string

const (
	startProgress  startPhase = "progress"
	startChooseMFA startPhase = "choose-mfa"
	startEnterCode startPhase = "enter-code"
	startConnected startPhase = "connected"
	startFailed    startPhase = "failed"
)

type startUpdate struct {
	ID      uint64
	Phase   startPhase
	Message string
}

type startReply struct {
	ID    uint64
	Value string
}

const maxReplyBytes = 512

// The daemon keeps the current QR code or MFA prompt available for a terminal
// that attaches or reattaches after login has already started.
type startSession struct {
	mu             sync.Mutex
	update         startUpdate
	changed        chan struct{}
	reply          chan string
	checkConnected func(context.Context) (bool, error)
	reconnect      chan struct{}
	watching       atomic.Bool
}

func (s *startSession) Notify(message string) {
	s.publish(startProgress, message, nil)
}

func (s *startSession) WaitForTerminal(ctx context.Context) error {
	for !s.watching.Load() {
		if err := waitForPoll(ctx); err != nil {
			return err
		}
	}
	return nil
}

func (s *startSession) Choose(ctx context.Context, prompt string) (string, error) {
	return s.prompt(ctx, startChooseMFA, prompt)
}

func (s *startSession) ReadCode(ctx context.Context, prompt string) (string, error) {
	return s.prompt(ctx, startEnterCode, prompt)
}

func (s *startSession) Connected(check func(context.Context) (bool, error)) <-chan struct{} {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.checkConnected = check
	s.publishLocked(startConnected, "VPN connected.", nil)
	return s.reconnect
}

func (s *startSession) publish(phase startPhase, message string, reply chan string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.publishLocked(phase, message, reply)
}

func (s *startSession) publishLocked(phase startPhase, message string, reply chan string) {
	s.update = startUpdate{ID: s.update.ID + 1, Phase: phase, Message: message}
	s.reply = reply
	close(s.changed)
	s.changed = make(chan struct{})
}

func (s *startSession) prompt(ctx context.Context, phase startPhase, message string) (string, error) {
	reply := make(chan string, 1)
	s.publish(phase, message, reply)
	select {
	case <-ctx.Done():
		return "", ctx.Err()
	case value := <-reply:
		return value, nil
	}
}

func listenForStart(path string) (net.Listener, error) {
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return nil, err
	}
	listener, err := net.Listen("unix", path)
	if !errors.Is(err, syscall.EADDRINUSE) {
		return listener, err
	}
	conn, dialErr := net.DialTimeout("unix", path, time.Second)
	if dialErr == nil {
		conn.Close()
	}
	if !errors.Is(dialErr, syscall.ECONNREFUSED) {
		return nil, err
	}
	// The supervised process may have been stopped before unlinking its socket.
	if err := os.Remove(path); err != nil {
		return nil, err
	}
	return net.Listen("unix", path)
}

// ServeStart exposes startup progress to make start inside the same container.
func ServeStart(ctx context.Context, run func(context.Context) error) error {
	listener, err := listenForStart(startSocket)
	if err != nil {
		return fmt.Errorf("failed to open the startup socket: %w", err)
	}
	defer listener.Close()
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	session := &startSession{changed: make(chan struct{}), reconnect: make(chan struct{}, 1)}
	session.publish(startProgress, "Signing in to Feilian…", nil)
	go func() {
		for {
			conn, err := listener.Accept()
			if err != nil {
				return
			}
			go session.serve(ctx, conn)
		}
	}()
	err = run(WithInteraction(ctx, session))
	if err != nil && ctx.Err() == nil {
		session.publish(startFailed, err.Error(), nil)
		// Leave the result available if the daemon failed before make start attached.
		timer := time.NewTimer(3 * time.Second)
		defer timer.Stop()
		select {
		case <-ctx.Done():
		case <-timer.C:
		}
	}
	return err
}

func (s *startSession) serve(ctx context.Context, conn net.Conn) {
	encoder := json.NewEncoder(conn)
	if !s.watching.CompareAndSwap(false, true) {
		defer conn.Close()
		_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
		_ = encoder.Encode(startUpdate{Phase: startFailed, Message: "Another make start is already following the login."})
		return
	}
	defer func() {
		_ = conn.Close()
		s.watching.Store(false)
	}()
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer stop()
	go func() {
		defer cancel()
		scanner := bufio.NewScanner(conn)
		scanner.Buffer(make([]byte, maxReplyBytes), maxReplyBytes)
		for scanner.Scan() {
			if ctx.Err() != nil {
				return
			}
			var response startReply
			if err := json.Unmarshal(scanner.Bytes(), &response); err != nil {
				return
			}
			s.mu.Lock()
			if response.ID == s.update.ID && s.reply != nil {
				s.reply <- strings.TrimSpace(response.Value)
				s.publishLocked(startProgress, "Continuing verification…", nil)
			}
			s.mu.Unlock()
		}
	}()
	for first := true; ; first = false {
		s.mu.Lock()
		update, changed, checkConnected := s.update, s.changed, s.checkConnected
		s.mu.Unlock()
		if first && update.Phase == startConnected && checkConnected != nil {
			connected, err := checkConnected(ctx)
			if err != nil {
				update = startUpdate{Phase: startFailed, Message: err.Error()}
			} else if !connected {
				s.publish(startProgress, "VPN disconnected. Reconnecting…", nil)
				s.reconnect <- struct{}{}
				continue
			}
		}
		_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
		if err := encoder.Encode(update); err != nil {
			return
		}
		if update.Phase == startConnected || update.Phase == startFailed {
			return
		}
		select {
		case <-ctx.Done():
			return
		case <-changed:
		}
	}
}

func dialStart(ctx context.Context) (net.Conn, error) {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	dialer := net.Dialer{}
	for {
		conn, err := dialer.DialContext(ctx, "unix", startSocket)
		if err == nil {
			return conn, nil
		}
		if !errors.Is(err, os.ErrNotExist) && !errors.Is(err, syscall.ECONNREFUSED) {
			return nil, err
		}
		if err := waitForPoll(ctx); err != nil {
			return nil, err
		}
	}
}

type terminalReply struct {
	reply startReply
	err   error
}

// WaitForVPN runs in the container exec attached to the caller's terminal.
func WaitForVPN(ctx context.Context) error {
	conn, err := dialStart(ctx)
	if err != nil {
		return fmt.Errorf("could not attach to VPN startup: %w", err)
	}
	defer conn.Close()
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	updates := make(chan startUpdate)
	readError := make(chan error, 1)
	go func() {
		defer close(updates)
		defer close(readError)
		decoder := json.NewDecoder(conn)
		for {
			var update startUpdate
			if err := decoder.Decode(&update); err != nil {
				readError <- err
				return
			}
			select {
			case updates <- update:
			case <-ctx.Done():
				return
			}
		}
	}()

	terminal := int(os.Stdin.Fd())
	interactive := term.IsTerminal(terminal)
	var codeState *term.State
	defer func() {
		if codeState != nil {
			_ = term.Restore(terminal, codeState)
		}
	}()
	stdin := bufio.NewReader(os.Stdin)
	var replies <-chan terminalReply
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case update, ok := <-updates:
			if !ok {
				if err := ctx.Err(); err != nil {
					return err
				}
				return fmt.Errorf("lost the VPN startup session: %w", <-readError)
			}
			switch update.Phase {
			case startConnected:
				fmt.Println(update.Message)
				return nil
			case startFailed:
				return errors.New(update.Message)
			case startChooseMFA, startEnterCode:
				if !interactive {
					return errors.New("VPN verification requires a terminal. Run make start interactively.")
				}
				if update.Phase == startEnterCode {
					// Disable driver echo before the password reader shows its prompt.
					state, err := term.MakeRaw(terminal)
					if err != nil {
						return fmt.Errorf("could not disable terminal echo: %w", err)
					}
					codeState = state
				} else {
					fmt.Print(update.Message)
				}
				input := make(chan terminalReply, 1)
				replies = input
				go func() {
					var result terminalReply
					result.reply.ID = update.ID
					if update.Phase == startEnterCode {
						reader := term.NewTerminal(struct {
							io.Reader
							io.Writer
						}{stdin, os.Stdout}, "")
						result.reply.Value, result.err = reader.ReadPassword(update.Message)
						if errors.Is(result.err, term.ErrPasteIndicator) {
							result.err = nil
						}
					} else {
						result.reply.Value, result.err = stdin.ReadString('\n')
					}
					input <- result
				}()
			default:
				fmt.Println(update.Message)
			}
		case result := <-replies:
			replies = nil
			if codeState != nil {
				if err := term.Restore(terminal, codeState); err != nil {
					return fmt.Errorf("could not restore terminal settings: %w", err)
				}
				codeState = nil
			}
			if result.err != nil {
				return fmt.Errorf("could not read terminal input: %w", result.err)
			}
			_ = conn.SetWriteDeadline(time.Now().Add(5 * time.Second))
			data, err := json.Marshal(result.reply)
			if err != nil {
				return err
			}
			if len(data)+1 > maxReplyBytes {
				return errors.New("verification input too long. Run make start again to retry")
			}
			if _, err := conn.Write(append(data, '\n')); err != nil {
				return fmt.Errorf("could not send verification input: %w", err)
			}
		}
	}
}
