// claudeline for Windows: the same coding agent as the macOS version, built for Windows Terminal
// and PowerShell. Claude runs through Claude Code with each user's own claude.ai login; OpenAI,
// Gemini, OpenRouter and custom endpoints use each user's own keys (Windows Credential Manager).
package main

import (
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"

	"golang.org/x/term"
)

const installPS1 = "https://raw.githubusercontent.com/kuestasp/claudeline/main/install.ps1"

func usageText() string {
	return c("✻ claudeline", "1;38;5;173") + ` — coding agent for ` + platformName + `

  claudeline [--yolo] [--minimal] [--no-anim]
                               open the coding agent (Claude subscription, OpenAI, Gemini, OpenRouter)
                               --yolo runs tools without asking · --minimal shows only [model] in the
                               prompt · --no-anim skips the intro animation
  claudeline status            account, plan limits, today's usage
  claudeline update            download and install the latest version
  claudeline login / logout    sign in or out of your Claude account (browser)
  claudeline account           who you're signed in as
  claudeline limits            5-hour / weekly plan limits
  claudeline usage [--days N]  tokens per model, today plus the previous N days
  claudeline projects [--pick] list saved projects, or pick one (prints its path)
  claudeline provider add <name> <url> [model …]
                               add an OpenAI-compatible API on this PC (key prompted, or read from stdin)
  claudeline provider list | remove <name>
  claudeline init pwsh         PowerShell prompt + cc command (the installer offers to add it)
  claudeline font              install the icon font and set it in Windows Terminal (also done on first start)

  CLAUDELINE_NO_INTRO=1        skip the intro animation
  CLAUDELINE_NO_ANIM=1         same as --no-anim
  CLAUDELINE_ASCII=1           prompt without Nerd Font glyphs
`
}

// exit restores the console before leaving, since os.Exit skips main's defer.
func exit(code int) {
	restoreConsole()
	os.Exit(code)
}

func fail(msg string, code int) {
	fmt.Fprintln(os.Stderr, "claudeline: "+msg)
	exit(code)
}

func flagValue(args []string, name string) (string, bool) {
	for i, a := range args {
		if a == name && i+1 < len(args) {
			return args[i+1], true
		}
	}
	return "", false
}

func hasFlag(args []string, name string) bool {
	for _, a := range args {
		if a == name {
			return true
		}
	}
	return false
}

// isReplArgs: no arguments, or only the REPL's own flags in any order.
func isReplArgs(args []string) bool {
	for _, a := range args {
		if a != "--yolo" && a != "--minimal" && a != "--no-anim" {
			return false
		}
	}
	return true
}

func main() {
	enableVT()
	defer restoreConsole()
	args := os.Args[1:]
	first := ""
	if len(args) > 0 {
		first = args[0]
	}
	if isReplArgs(args) {
		// Set before the REPL starts: the intro reads it.
		if hasFlag(args, "--no-anim") {
			os.Setenv("CLAUDELINE_NO_ANIM", "1")
		}
		newRepl(hasFlag(args, "--yolo"), hasFlag(args, "--minimal")).run()
		return
	}
	switch first {
	case "status":
		ok := cmdAccount()
		out("\n")
		if ok {
			cmdLimits()
			out("\n")
		}
		cmdUsage(0)
	case "login":
		if !claudeLogin() {
			fail("login was cancelled or failed", 1)
		}
		cmdAccount()
	case "logout":
		claudeLogout()
	case "account", "whoami":
		if !cmdAccount() {
			exit(1)
		}
	case "limits":
		if !cmdLimits() {
			exit(1)
		}
	case "usage":
		days := 0
		if v, ok := flagValue(args, "--days"); ok {
			n, err := strconv.Atoi(v)
			if err != nil || n < 0 {
				fail("--days needs a number ≥ 0", 2)
			}
			days = n
		}
		cmdUsage(days)
	case "projects":
		cmdProjects(hasFlag(args, "--pick"))
	case "prompt":
		dir, ok := flagValue(args, "--cwd")
		if !ok {
			dir = cwd()
		}
		okFlag, _ := flagValue(args, "--ok")
		fmt.Print(buildPrompt(dir, !strings.EqualFold(okFlag, "false")))
	case "font":
		os.Remove(filepath.Join(configDir(), "font-setup"))
		os.Remove(filepath.Join(configDir(), "font-setup-failed"))
		ensureFont()
	case "refresh":
		refreshStatus()
		os.Remove(statusCachePath() + ".lock")
	case "init":
		fmt.Print(powershellInit())
	case "provider":
		cmdProvider(args[1:])
	case "update":
		if platformName != "Windows" {
			fail("update is for the Windows build; on macOS run: claudeline update (Swift version)", 2)
		}
		cmd := exec.Command("powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass", "-Command", "irm "+installPS1+" | iex")
		cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
		if err := runIgnoringInterrupt(cmd); err != nil {
			exit(1)
		}
	case "-h", "--help", "help":
		fmt.Print(usageText())
	case "--version", "version":
		fmt.Println("claudeline " + version + " (" + platformName + ")")
	default:
		fmt.Print(usageText())
		exit(2)
	}
}

// version is set at build time: -ldflags "-X main.version=…"
var version = "dev"

func cmdProjects(pick bool) {
	projects := loadConfig().Projects
	if len(projects) == 0 {
		fail("no saved projects yet — open claudeline and use /projects", 1)
	}
	if !pick {
		println2(c("✻ claudeline projects", "1;38;5;173"))
		var rows [][]string
		for _, p := range projects {
			rows = append(rows, []string{p.Name, abbreviatePath(p.Path)})
		}
		printTable([]string{"project", "path"}, rows, false)
		return
	}
	// stdout is captured by the shell (cc); draw the picker on the console itself.
	if con, err := openConsoleOut(); err == nil {
		ui = con
		defer con.Close()
	}
	rows, search := make([]string, len(projects)), make([]string, len(projects))
	for i, p := range projects {
		rows[i] = padRight(p.Name, 24) + "  " + abbreviatePath(p.Path)
		search[i] = p.Name + " " + p.Path
	}
	i := pickList("Projects", rows, search, 0)
	if i < 0 {
		exit(130)
	}
	fmt.Println(projects[i].Path)
}

func cmdProvider(args []string) {
	sub := "list"
	if len(args) > 0 {
		sub = args[0]
	}
	switch sub {
	case "add":
		if len(args) < 3 {
			fail("usage: claudeline provider add <name> <url> [model …]", 2)
		}
		var key string
		if term.IsTerminal(int(os.Stdin.Fd())) {
			key = askSecret("API key for " + args[1] + " (hidden): ")
		} else {
			line, _ := readPlainLine()
			key = strings.TrimSpace(line)
		}
		if key == "" {
			fail("no API key given", 1)
		}
		entry, err := addCustomProvider(args[1], args[2], key, args[3:])
		if err != nil {
			fail(err.Error(), 1)
		}
		models := ""
		if len(entry.Models) > 0 {
			models = " · models: " + strings.Join(entry.Models, ", ")
		}
		fmt.Println("added " + entry.ID + " → " + entry.BaseURL + models)
	case "remove", "rm":
		if len(args) != 2 {
			fail("usage: claudeline provider remove <name>", 2)
		}
		removed, err := removeCustomProvider(args[1])
		if err != nil {
			fail(err.Error(), 1)
		}
		if removed {
			fmt.Println("removed " + args[1])
		} else {
			fmt.Println("no custom provider named " + args[1])
		}
	default:
		list := loadCustomProviders()
		if len(list) == 0 {
			fmt.Println("no custom providers — claudeline provider add <name> <url>")
		}
		for _, p := range list {
			state := "missing"
			if _, ok := secretLoad(p.ID); ok {
				state = "set"
			}
			fmt.Printf("%s  %s  %s  key: %s\n", p.ID, p.BaseURL, strings.Join(p.Models, ", "), state)
		}
	}
}
