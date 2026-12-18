package headless

import (
	"errors"
	"fmt"
	"os"
	"os/user"
)

var ErrIncompleteToken = errors.New("RPC token file is incomplete")

type Token struct {
	CorplinkUser  string
	CorplinkToken string
}

// NewToken creates a new Token instance by reading rpcConf file.
func NewToken(rpcConf string) (Token, error) {
	currentUser, err := user.Current()
	if err != nil {
		return Token{}, fmt.Errorf("failed to read user name: %w", err)
	}
	token, err := os.ReadFile(rpcConf)
	if err != nil {
		return Token{}, fmt.Errorf("failed to read token file: %w", err)
	}
	if len(token) < 32 {
		return Token{}, ErrIncompleteToken
	}
	if len(token) > 32 {
		return Token{}, fmt.Errorf("token file must be 32 bytes, got %d", len(token))
	}
	return Token{
		CorplinkUser:  currentUser.Username,
		CorplinkToken: string(token),
	}, nil
}
