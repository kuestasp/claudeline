package main

import (
	"context"
	"os"
	"os/exec"
	"os/signal"
	"sync"
)

// One ctrl-c listener for the whole session. Subscribing per reply left gaps where Go's default
// handling was back and a ctrl-c killed claudeline; at the prompt the editor reads ctrl-c as a key.
var (
	interruptOnce   sync.Once
	interruptMu     sync.Mutex
	interruptCancel context.CancelFunc
)

func installInterrupt() {
	interruptOnce.Do(func() {
		ch := make(chan os.Signal, 1)
		signal.Notify(ch, os.Interrupt)
		go func() {
			for range ch {
				interruptMu.Lock()
				cancel := interruptCancel
				interruptMu.Unlock()
				if cancel != nil {
					cancel()
				}
			}
		}()
	})
}

// While a reply streams, ctrl-c cancels it instead of quitting claudeline.
func interruptibleContext() (context.Context, func()) {
	ctx, cancel := context.WithCancel(context.Background())
	interruptMu.Lock()
	interruptCancel = cancel
	interruptMu.Unlock()
	return ctx, func() {
		interruptMu.Lock()
		interruptCancel = nil
		interruptMu.Unlock()
		cancel()
	}
}

// runIgnoringInterrupt runs an attached child; ctrl-c reaches the child but not claudeline.
func runIgnoringInterrupt(cmd *exec.Cmd) error {
	ch := make(chan os.Signal, 1)
	signal.Notify(ch, os.Interrupt)
	defer signal.Stop(ch)
	return cmd.Run()
}
