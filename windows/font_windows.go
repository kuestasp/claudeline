//go:build windows

package main

import (
	"encoding/json"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
	"golang.org/x/sys/windows/registry"
)

// ensureFont installs the MesloLGS Nerd Font for the current user (no admin) and makes it the
// Windows Terminal default, so prompt icons render without manual setup — also for people who
// installed claudeline before the installer did this. Runs at most once per font version.

const (
	fontVersion = "meslo-3.5.1"
	fontBase    = "https://raw.githubusercontent.com/ryanoasis/nerd-fonts/v3.5.1/patched-fonts/Meslo/S"
	fontFace    = "MesloLGS Nerd Font"

	fontFailedMarker = "font-setup-failed"
)

var fontStyles = map[string]string{"Regular": "Regular", "Bold": "Bold", "Italic": "Italic", "BoldItalic": "Bold Italic"}

func userFontDir() string {
	return filepath.Join(os.Getenv("LOCALAPPDATA"), "Microsoft", "Windows", "Fonts")
}

func fontInstalled() bool {
	for _, dir := range []string{userFontDir(), filepath.Join(os.Getenv("WINDIR"), "Fonts")} {
		if _, err := os.Stat(filepath.Join(dir, "MesloLGSNerdFont-Regular.ttf")); err == nil {
			return true
		}
	}
	return false
}

// fontRetryAfter: after a failed download, don't try again at every start for this long.
const fontRetryAfter = 24 * time.Hour

func ensureFont() {
	marker := filepath.Join(configDir(), "font-setup")
	failMarker := filepath.Join(configDir(), fontFailedMarker)
	if data, _ := os.ReadFile(marker); string(data) == fontVersion && fontInstalled() {
		return
	}
	var changed []string
	if !fontInstalled() {
		if info, err := os.Stat(failMarker); err == nil && time.Since(info.ModTime()) < fontRetryAfter {
			return
		}
		println2(c("  setting up the icon font (one time)…", "90"))
		if err := installFont(); err == nil {
			changed = append(changed, "installed "+fontFace)
			os.Remove(failMarker)
		} else {
			os.MkdirAll(configDir(), 0o700)
			os.WriteFile(failMarker, []byte(err.Error()), 0o600)
			println2(c("  ✗ couldn't download the icon font — will retry tomorrow (claudeline font retries now)", "33"))
		}
	}
	if fontInstalled() && setTerminalFont() {
		changed = append(changed, "set it as the Windows Terminal font")
	}
	if fontInstalled() {
		os.MkdirAll(configDir(), 0o700)
		os.WriteFile(marker, []byte(fontVersion), 0o600)
	}
	if len(changed) > 0 {
		println2(c("  ✓ "+strings.Join(changed, " and ")+" — open a new tab if icons still show as boxes", "90"))
	}
}

var (
	gdi32                = windows.NewLazySystemDLL("gdi32.dll")
	user32               = windows.NewLazySystemDLL("user32.dll")
	procAddFontResource  = gdi32.NewProc("AddFontResourceW")
	procSendMessageTimeo = user32.NewProc("SendMessageTimeoutW")
)

func installFont() error {
	dir := userFontDir()
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	key, _, err := registry.CreateKey(registry.CURRENT_USER, `Software\Microsoft\Windows NT\CurrentVersion\Fonts`, registry.SET_VALUE)
	if err != nil {
		return err
	}
	defer key.Close()
	// Fail fast when GitHub is unreachable; the overall timeout still bounds slow downloads.
	client := &http.Client{
		Timeout: 60 * time.Second,
		Transport: &http.Transport{
			Proxy:                 http.ProxyFromEnvironment,
			DialContext:           (&net.Dialer{Timeout: 5 * time.Second}).DialContext,
			TLSHandshakeTimeout:   5 * time.Second,
			ResponseHeaderTimeout: 10 * time.Second,
		},
	}
	for style, label := range fontStyles {
		file := "MesloLGSNerdFont-" + style + ".ttf"
		target := filepath.Join(dir, file)
		resp, err := client.Get(fontBase + "/" + file)
		if err != nil {
			return err
		}
		if resp.StatusCode != 200 {
			resp.Body.Close()
			return os.ErrNotExist
		}
		f, err := os.Create(target)
		if err == nil {
			_, err = io.Copy(f, resp.Body)
			f.Close()
		}
		resp.Body.Close()
		if err != nil {
			os.Remove(target)
			return err
		}
		key.SetStringValue(fontFace+" "+label+" (TrueType)", target)
		// Load it now so this session's apps can use it without signing out.
		if p, err := windows.UTF16PtrFromString(target); err == nil {
			procAddFontResource.Call(uintptr(unsafe.Pointer(p)))
		}
	}
	const hwndBroadcast, wmFontChange, smtoAbortIfHung = 0xffff, 0x001D, 0x0002
	var result uintptr
	procSendMessageTimeo.Call(hwndBroadcast, wmFontChange, 0, 0, smtoAbortIfHung, 1000, uintptr(unsafe.Pointer(&result)))
	return nil
}

// setTerminalFont sets the default font of Windows Terminal (stable, preview, unpackaged) and keeps
// a backup. Settings files with comments are left alone (encoding/json can't keep them).
func setTerminalFont() bool {
	local := os.Getenv("LOCALAPPDATA")
	paths := []string{
		filepath.Join(local, "Packages", "Microsoft.WindowsTerminal_8wekyb3d8bbwe", "LocalState", "settings.json"),
		filepath.Join(local, "Packages", "Microsoft.WindowsTerminalPreview_8wekyb3d8bbwe", "LocalState", "settings.json"),
		filepath.Join(local, "Microsoft", "Windows Terminal", "settings.json"),
	}
	changed := false
	for _, path := range paths {
		raw, err := os.ReadFile(path)
		if err != nil || strings.Contains(string(raw), fontFace) {
			continue
		}
		var settings map[string]any
		if json.Unmarshal(raw, &settings) != nil {
			continue
		}
		profiles, ok := settings["profiles"].(map[string]any)
		if !ok {
			if settings["profiles"] != nil {
				continue // old list format
			}
			profiles = map[string]any{}
			settings["profiles"] = profiles
		}
		defaults, _ := profiles["defaults"].(map[string]any)
		if defaults == nil {
			defaults = map[string]any{}
			profiles["defaults"] = defaults
		}
		font, _ := defaults["font"].(map[string]any)
		if font == nil {
			font = map[string]any{}
			defaults["font"] = font
		}
		font["face"] = fontFace
		out, err := json.MarshalIndent(settings, "", "    ")
		if err != nil {
			continue
		}
		os.WriteFile(path+".claudeline-backup", raw, 0o600)
		if os.WriteFile(path, out, 0o600) == nil {
			changed = true
		}
	}
	return changed
}
