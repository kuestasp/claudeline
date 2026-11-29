package main

import (
	"context"
	"os"
	"os/exec"
	"os/signal"
)

// While a reply streams, ctrl-c cancels it instead of quitting claudeline.
func interruptibleContext() (context.Context, func()) {
	ctx, cancel := context.WithCancel(context.Background())
	ch := make(chan os.Signal, 1)
	signal.Notify(ch, os.Interrupt)
	done := make(chan struct{})
	go func() {
		select {
		case <-ch:
			cancel()
		case <-done:
		}
	}()
	return ctx, func() {
		signal.Stop(ch)
		close(done)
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
