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
	"sync/atomic"
	"syscall"
	"time"

	"golang.org/x/term"
)

const startSocket = "/opt/Corplink/.first-start/start.sock"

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

var errTerminalLost = errors.New("lost the sign-in terminal. Run make destroy, then make start")

// One supervised client owns the VPN. Only its first launch has a terminal.
type startSession struct {
	conn      net.Conn
	id        uint64
	replies   chan startReply
	cancel    context.CancelCauseFunc
	connected atomic.Bool
}

func (s *startSession) RequireTerminal() error {
	if s.conn == nil {
		return errors.New("sign-in requires a terminal. Run make destroy, then make start")
	}
	return nil
}

func (s *startSession) send(phase startPhase, message string) error {
	if err := s.RequireTerminal(); err != nil {
		return err
	}
	s.id++
	if err := s.conn.SetWriteDeadline(time.Now().Add(5 * time.Second)); err != nil {
		return err
	}
	return json.NewEncoder(s.conn).Encode(startUpdate{ID: s.id, Phase: phase, Message: message})
}

func (s *startSession) Notify(message string) {
	if s.conn != nil {
		if err := s.send(startProgress, message); err != nil {
			s.cancel(errTerminalLost)
		}
	}
}

func (s *startSession) Choose(ctx context.Context, prompt string) (string, error) {
	return s.prompt(ctx, startChooseMFA, prompt)
}

func (s *startSession) ReadCode(ctx context.Context, prompt string) (string, error) {
	return s.prompt(ctx, startEnterCode, prompt)
}

func (s *startSession) Connected() {
	if s.conn != nil {
		// The terminal can close as soon as it receives the success message.
		s.connected.Store(true)
		_ = s.send(startConnected, "VPN connected.")
		_ = s.conn.Close()
		s.conn = nil
	}
}

func (s *startSession) prompt(ctx context.Context, phase startPhase, message string) (string, error) {
	if err := s.send(phase, message); err != nil {
		return "", err
	}
	for {
		select {
		case <-ctx.Done():
			return "", ctx.Err()
		case response := <-s.replies:
			if response.ID == s.id {
				return strings.TrimSpace(response.Value), nil
			}
		}
	}
}

// Watch the socket even while the client is waiting for a QR scan or push.
func (s *startSession) readReplies(ctx context.Context, conn net.Conn) {
	scanner := bufio.NewScanner(conn)
	scanner.Buffer(make([]byte, maxReplyBytes), maxReplyBytes)
	for scanner.Scan() {
		var response startReply
		if err := json.Unmarshal(scanner.Bytes(), &response); err != nil {
			break
		}
		select {
		case s.replies <- response:
		case <-ctx.Done():
			return
		}
	}
	if !s.connected.Load() {
		s.cancel(errTerminalLost)
	}
}

// The private socket directory persists in the container's writable layer.
// Its creation claims the one interactive start, even if sign-in is interrupted.
func ServeStart(ctx context.Context, run func(context.Context) error) error {
	return serveStart(ctx, startSocket, run)
}

func serveStart(ctx context.Context, path string, run func(context.Context) error) error {
	if err := os.Mkdir(filepath.Dir(path), 0o700); err != nil {
		if errors.Is(err, os.ErrExist) {
			return run(WithInteraction(ctx, &startSession{}))
		}
		return fmt.Errorf("failed to create startup directory: %w", err)
	}
	listener, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		return fmt.Errorf("failed to open the startup socket: %w", err)
	}
	stop := context.AfterFunc(ctx, func() { _ = listener.Close() })
	_ = listener.SetDeadline(time.Now().Add(time.Minute))
	conn, err := listener.Accept()
	stop()
	_ = listener.Close()
	if err != nil {
		return fmt.Errorf("waiting for the first sign-in terminal: %w", err)
	}
	return runWithTerminal(ctx, conn, run)
}

func runWithTerminal(ctx context.Context, conn net.Conn, run func(context.Context) error) error {
	defer conn.Close()
	ctx, cancel := context.WithCancelCause(ctx)
	defer cancel(nil)
	session := &startSession{conn: conn, replies: make(chan startReply), cancel: cancel}
	go session.readReplies(ctx, conn)
	if err := session.send(startProgress, "Signing in to Feilian…"); err != nil {
		return errTerminalLost
	}
	err := run(WithInteraction(ctx, session))
	if context.Cause(ctx) == errTerminalLost {
		return errTerminalLost
	}
	if err != nil && ctx.Err() == nil && session.conn != nil {
		_ = session.send(startFailed, err.Error())
	}
	return err
}

func dialStart(ctx context.Context, path string) (net.Conn, error) {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	dialer := net.Dialer{}
	for {
		conn, err := dialer.DialContext(ctx, "unix", path)
		if err == nil {
			return conn, nil
		}
		if !errors.Is(err, os.ErrNotExist) && !errors.Is(err, syscall.ECONNREFUSED) {
			return nil, err
		}
		if err := waitForPoll(ctx, time.Second); err != nil {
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
	conn, err := dialStart(ctx, startSocket)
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
					return errors.New("VPN verification requires a terminal. Run make destroy, then make start interactively.")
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
				return errors.New("verification input too long")
			}
			if _, err := conn.Write(append(data, '\n')); err != nil {
				return fmt.Errorf("could not send verification input: %w", err)
			}
		}
	}
}
