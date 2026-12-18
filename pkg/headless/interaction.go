package headless

import "context"

// Interaction delivers login progress and verification prompts. Messages can
// contain a QR code and must only be shown to the attached user.
type Interaction interface {
	Notify(message string)
	WaitForTerminal(context.Context) error
	Choose(context.Context, string) (string, error)
	ReadCode(context.Context, string) (string, error)

	// Connected lets a returning user check the current VPN status and
	// request a reconnect. The channel is idle until a reconnect is requested.
	Connected(check func(context.Context) (bool, error)) <-chan struct{}
}

type interactionKey struct{}

// WithInteraction attaches an interactive login to a client run or a single step.
func WithInteraction(ctx context.Context, ui Interaction) context.Context {
	return context.WithValue(ctx, interactionKey{}, ui)
}

func interactionFrom(ctx context.Context) Interaction {
	ui, _ := ctx.Value(interactionKey{}).(Interaction)
	return ui
}
