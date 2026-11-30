//go:build windows

package main

import (
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"unsafe"

	"github.com/danieljoos/wincred"
	"golang.org/x/sys/windows"
)

const platformName = "Windows"

// Console state as found at startup, put back by restoreConsole so the parent shell isn't left changed.
var (
	savedModes   = map[windows.Handle]uint32{}
	savedOutCP   uint32
	savedInCP    uint32
	consoleSaved bool
)

// enableVT turns on ANSI escape processing for console output (Windows 10 1607+).
func enableVT() {
	for _, h := range []windows.Handle{windows.Stdout, windows.Stderr} {
		var mode uint32
		if windows.GetConsoleMode(h, &mode) == nil {
			savedModes[h] = mode
			windows.SetConsoleMode(h, mode|windows.ENABLE_VIRTUAL_TERMINAL_PROCESSING|windows.ENABLE_PROCESSED_OUTPUT)
		}
	}
	// UTF-8 output so box drawing and ✻ render.
	savedOutCP, _ = windows.GetConsoleOutputCP()
	savedInCP, _ = windows.GetConsoleCP()
	consoleSaved = true
	windows.SetConsoleOutputCP(65001)
	windows.SetConsoleCP(65001)
}

// restoreConsole puts back the code pages and output modes enableVT changed.
func restoreConsole() {
	if !consoleSaved {
		return
	}
	for h, mode := range savedModes {
		windows.SetConsoleMode(h, mode)
	}
	if savedOutCP != 0 {
		windows.SetConsoleOutputCP(savedOutCP)
	}
	if savedInCP != 0 {
		windows.SetConsoleCP(savedInCP)
	}
}

// enableVTInput makes arrow keys and pastes arrive as VT escape sequences, like on macOS/Linux.
func enableVTInput() {
	var mode uint32
	h := windows.Handle(os.Stdin.Fd())
	if windows.GetConsoleMode(h, &mode) == nil {
		windows.SetConsoleMode(h, mode|windows.ENABLE_VIRTUAL_TERMINAL_INPUT)
	}
}

var (
	kernel32                          = windows.NewLazySystemDLL("kernel32.dll")
	procGetNumberOfConsoleInputEvents = kernel32.NewProc("GetNumberOfConsoleInputEvents")
	procFlushConsoleInputBuffer       = kernel32.NewProc("FlushConsoleInputBuffer")
	procPeekConsoleInputW             = kernel32.NewProc("PeekConsoleInputW")
)

// keyPressed reports a pending key-down (not mouse/focus/resize events) and clears the input.
func keyPressed() bool {
	h := uintptr(windows.Stdin)
	var n uint32
	r, _, _ := procGetNumberOfConsoleInputEvents.Call(h, uintptr(unsafe.Pointer(&n)))
	if r == 0 || n == 0 {
		return false
	}
	// INPUT_RECORD is 20 bytes: EventType (2) + padding (2) + union (16); KEY_EVENT = 1, bKeyDown at offset 4.
	records := make([]byte, 20*n)
	var read uint32
	procPeekConsoleInputW.Call(h, uintptr(unsafe.Pointer(&records[0])), uintptr(n), uintptr(unsafe.Pointer(&read)))
	pressed := false
	for i := range read {
		rec := records[i*20:]
		if rec[0] == 1 && rec[4] != 0 {
			pressed = true
		}
	}
	procFlushConsoleInputBuffer.Call(h)
	return pressed
}

func configDir() string {
	// Same override as the Swift build, so tests never touch the user's real config.
	if d := os.Getenv("CLAUDELINE_CONFIG_DIR"); d != "" {
		return d
	}
	if d := os.Getenv("APPDATA"); d != "" {
		return filepath.Join(d, "claudeline")
	}
	home, _ := os.UserHomeDir()
	return filepath.Join(home, "AppData", "Roaming", "claudeline")
}

// openConsoleOut opens the console directly, bypassing a captured stdout.
func openConsoleOut() (*os.File, error) { return os.OpenFile("CONOUT$", os.O_RDWR, 0) }

// detach starts a background process with no console window that outlives the prompt call.
func detach(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{
		CreationFlags: windows.CREATE_NEW_PROCESS_GROUP | windows.DETACHED_PROCESS,
		HideWindow:    true,
	}
}

func openURL(url string) error {
	return exec.Command("rundll32", "url.dll,FileProtocolHandler", url).Start()
}

func copyToClipboard(text string) {
	cmd := exec.Command("clip.exe")
	cmd.Stdin = strings.NewReader(text)
	cmd.Run()
}

// chooseFolder shows the Windows folder picker (File Explorer dialog).
func chooseFolder(start string) (string, bool) {
	script := `Add-Type -AssemblyName System.Windows.Forms
$d = New-Object System.Windows.Forms.FolderBrowserDialog
$d.Description = 'Choose a project folder for claudeline'
$d.UseDescriptionForTitle = $true
$d.ShowNewFolderButton = $true
$d.SelectedPath = $env:CLAUDELINE_START
$owner = New-Object System.Windows.Forms.Form -Property @{TopMost = $true}
if ($d.ShowDialog($owner) -eq [System.Windows.Forms.DialogResult]::OK) { [Console]::Out.Write($d.SelectedPath) }`
	cmd := exec.Command("powershell.exe", "-NoProfile", "-STA", "-ExecutionPolicy", "Bypass", "-Command", script)
	cmd.Env = append(os.Environ(), "CLAUDELINE_START="+start)
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	out, err := cmd.Output()
	path := strings.TrimSpace(string(out))
	if err != nil || path == "" {
		return "", false
	}
	return path, true
}

// shellCommand runs a command line the way the bash tool does on macOS, with PowerShell.
func shellCommand(command string) *exec.Cmd {
	return exec.Command("powershell.exe", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", command)
}

// killProcessTree stops the shell and everything it started.
func killProcessTree(cmd *exec.Cmd) {
	kill := exec.Command("taskkill", "/T", "/F", "/PID", strconv.Itoa(cmd.Process.Pid))
	kill.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	if kill.Run() != nil {
		cmd.Process.Kill()
	}
}

const shellToolName = "powershell"
const shellToolDescription = "Run a PowerShell command in the working directory. Returns output and exit code."

func defaultEditorCommand(path string) *exec.Cmd {
	return exec.Command("notepad.exe", path)
}

// revealCommand selects path in File Explorer; the caller starts it detached. Explorer wants
// `/select,<path>` as one argument with its own quoting, so the command line is given verbatim,
// and the window must stay visible (detach() hides it).
func revealCommand(path string) *exec.Cmd {
	cmd := exec.Command("explorer.exe")
	cmd.SysProcAttr = &syscall.SysProcAttr{
		CmdLine:       `explorer.exe /select,"` + path + `"`,
		CreationFlags: windows.CREATE_NEW_PROCESS_GROUP | windows.DETACHED_PROCESS,
	}
	return cmd
}

// MARK: secrets — Windows Credential Manager (generic credentials, per user).

func secretTarget(account string) string { return "claudeline:" + account }

func secretSave(account, value string) error {
	cred := wincred.NewGenericCredential(secretTarget(account))
	cred.CredentialBlob = []byte(value)
	cred.Persist = wincred.PersistLocalMachine
	cred.UserName = "claudeline"
	return cred.Write()
}

func secretLoad(account string) (string, bool) {
	cred, err := wincred.GetGenericCredential(secretTarget(account))
	if err != nil {
		return "", false
	}
	return string(cred.CredentialBlob), true
}

func secretDelete(account string) {
	if cred, err := wincred.GetGenericCredential(secretTarget(account)); err == nil {
		cred.Delete()
	}
}

const secretStoreName = "Windows Credential Manager"
