//go:build darwin

package main

// macOS build of the Windows edition, used only to run and test the same code locally.
// Real macOS users install the Swift version from the repo root.

import (
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"

	"golang.org/x/sys/unix"
)

const platformName = "macOS (test build)"

func enableVT()       {}
func restoreConsole() {}
func enableVTInput()  {}

// keyPressed: non-blocking read with VMIN=0/VTIME=0 (poll() doesn't work on macOS ttys).
func keyPressed() bool {
	fd := int(os.Stdin.Fd())
	t, err := unix.IoctlGetTermios(fd, unix.TIOCGETA)
	if err != nil {
		return false
	}
	saved := *t
	raw := *t
	raw.Lflag &^= unix.ICANON | unix.ECHO
	raw.Cc[unix.VMIN] = 0
	raw.Cc[unix.VTIME] = 0
	unix.IoctlSetTermios(fd, unix.TIOCSETA, &raw)
	defer unix.IoctlSetTermios(fd, unix.TIOCSETA, &saved)
	b := make([]byte, 16)
	n, _ := unix.Read(fd, b)
	return n > 0
}

func configDir() string {
	// Same override as the Swift build, so tests never touch the user's real config.
	if d := os.Getenv("CLAUDELINE_CONFIG_DIR"); d != "" {
		return d
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, ".config", "claudeline-go")
}

func openConsoleOut() (*os.File, error) { return os.OpenFile("/dev/tty", os.O_RDWR, 0) }

func detach(cmd *exec.Cmd) { cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true} }

func openURL(url string) error { return exec.Command("/usr/bin/open", url).Start() }

func copyToClipboard(text string) {
	cmd := exec.Command("pbcopy")
	cmd.Stdin = strings.NewReader(text)
	cmd.Run()
}

func chooseFolder(start string) (string, bool) {
	script := `POSIX path of (choose folder with prompt "Choose a project folder for claudeline" default location (POSIX file "` +
		strings.ReplaceAll(start, `"`, `\"`) + `"))`
	out, err := exec.Command("osascript", "-e", "activate", "-e", script).Output()
	path := strings.TrimSpace(string(out))
	if err != nil || path == "" {
		return "", false
	}
	return path, true
}

func shellCommand(command string) *exec.Cmd {
	cmd := exec.Command("/bin/zsh", "-c", command)
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	return cmd
}

// killProcessTree stops the shell and everything in its process group.
func killProcessTree(cmd *exec.Cmd) {
	if syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL) != nil {
		cmd.Process.Kill()
	}
}

const shellToolName = "bash"
const shellToolDescription = "Run a shell command with zsh in the working directory. Returns output and exit code."

// defaultEditorCommand: TextEdit, waiting until the file is closed.
func defaultEditorCommand(path string) *exec.Cmd {
	return exec.Command("/usr/bin/open", "-e", "-W", path)
}

// revealCommand shows path in Finder; the caller starts it detached.
func revealCommand(path string) *exec.Cmd {
	cmd := exec.Command("/usr/bin/open", "-R", path)
	detach(cmd)
	return cmd
}

// MARK: secrets — test build only: a 0600 JSON file. The Windows build uses Credential Manager.

func secretFile() string { return filepath.Join(configDir(), "secrets.json") }

func secretAll() map[string]string {
	m := map[string]string{}
	if data, err := os.ReadFile(secretFile()); err == nil {
		json.Unmarshal(data, &m)
	}
	return m
}

func secretSave(account, value string) error {
	m := secretAll()
	m[account] = value
	os.MkdirAll(configDir(), 0o700)
	data, _ := json.Marshal(m)
	return os.WriteFile(secretFile(), data, 0o600)
}

func secretLoad(account string) (string, bool) {
	v, ok := secretAll()[account]
	return v, ok
}

func secretDelete(account string) {
	m := secretAll()
	delete(m, account)
	data, _ := json.Marshal(m)
	os.WriteFile(secretFile(), data, 0o600)
}

const secretStoreName = "a private file (test build)"

// ensureFont: the macOS app sets up its font itself (Swift version); nothing to do in this test build.
func ensureFont() {}
