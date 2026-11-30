# claudeline

A terminal coding agent for **Windows** and **macOS**. Use Claude with your own Claude Pro/Max subscription (through Claude Code, no API key), or OpenAI, Google Gemini, OpenRouter and any OpenAI-compatible API with your own keys.

## Install on Windows

Paste this into **PowerShell** (Windows 10/11, Windows Terminal recommended):

```powershell
irm https://raw.githubusercontent.com/kuestasp/claudeline/main/install.ps1 | iex
```

It downloads `claudeline.exe` from the latest release into `%LOCALAPPDATA%\Programs\claudeline`, adds it to your PATH, installs the **MesloLGS Nerd Font** for your user and sets it as the Windows Terminal font (keeping a backup of its settings), then asks before adding the prompt to your PowerShell profile. No admin rights needed. Run it again (or `claudeline update`) to update.

- Keys are stored in **Windows Credential Manager**. Settings live in `%APPDATA%\claudeline`.
- `/projects` opens the Windows folder picker. The agent's shell tool runs **PowerShell**.
- For the Claude provider install Claude Code: `irm https://claude.ai/install.ps1 | iex`
- The Windows edition is in [`windows/`](windows) (Go). Every change is built and tested on Windows by GitHub Actions.

## Install on macOS

Requirements: macOS 13+ and Xcode Command Line Tools (`xcode-select --install`). Claude Code is needed only for the Claude provider (`curl -fsSL https://claude.ai/install.sh | bash`).

Paste this into Terminal:

```sh
curl -fsSL https://raw.githubusercontent.com/kuestasp/claudeline/main/get.sh | zsh
```

Or clone it yourself:

```sh
git clone https://github.com/kuestasp/claudeline.git
cd claudeline && ./install.sh
```

The installer builds from source, installs `claudeline` to `~/.local/bin`, downloads the **MesloLGS Nerd Font** into `~/Library/Fonts` and switches Terminal.app's profiles to it, then asks before changing your shell prompt. Run the same command again to update.

Linux isn't supported.

## What you need

| | Windows | macOS |
|---|---|---|
| System | Windows 10 (1809+) or 11 | macOS 13+ |
| Terminal | Windows Terminal (recommended) or PowerShell | Terminal.app, iTerm2, … |
| Build tools | none (ready-made .exe) | Xcode Command Line Tools |
| Font | installed automatically | installed automatically |
| Claude provider | Claude Code + your Claude Pro/Max login | same |
| Other providers | an API key (`/connect`) | same |

**Fonts:** the prompt and the intro use icons from [Nerd Fonts](https://www.nerdfonts.com) (MesloLGS, v3.5.1, downloaded from the official project). If your terminal still shows boxes, pick "MesloLGS Nerd Font" in its font settings and open a new window — or set `CLAUDELINE_ASCII=1` for a prompt without icons.

## Use

```sh
claudeline
```

On first start you sign in. Each person uses **their own** account:

- **Claude**: opens your browser to sign in with your Claude account. claudeline keeps its own login, separate from any `claude` login already on the machine.
- **OpenAI / Gemini / OpenRouter**: paste an API key. It's stored in your macOS Keychain.

Type `/` to see all commands. The main ones:

| Command | What it does |
|---|---|
| `/connect` | paste an API key (and its URL for other APIs) — the provider and its models are detected |
| `/model` | pick any model from any provider you're signed in to |
| `/projects` | choose a folder in Finder / File Explorer (offers to create AGENTS.md) or reopen a saved one |
| `/init` | write AGENTS.md for the current folder |
| `/system edit` | your own system prompt, used with every model |
| `/login`, `/logout` | manage accounts |
| `/retry` | resend your last message in a fresh conversation |
| `/yolo` | let tools run without asking |

Other commands: `claudeline status` (account, plan limits, usage), `claudeline --help`.

## Adding API keys

Type `/connect` and paste a key:

- **OpenAI**, **Gemini** (`AIza…`) and **OpenRouter** (`sk-or-…`) keys are recognised; just press Enter at the URL question for OpenAI.
- **Any other OpenAI-compatible API** (a proxy, a self-hosted server, another vendor): paste its URL too — `https://host/v1` or the full `…/v1/chat/completions` both work.

claudeline checks the key, reads the API's model list, and lets you pick a model. If an API has no model list, you can type the model names instead. Keys are stored only on your computer (Keychain / Credential Manager). Scripts can use `claudeline provider add <name> <url> [model …]` (key from stdin); `claudeline provider remove <name>` deletes one.

## Where data is stored

Everything stays on your computer:

| | Windows | macOS |
|---|---|---|
| settings, projects, SYSTEM.md, claudeline's own Claude login | `%APPDATA%\claudeline` | `~/.config/claudeline` |
| API keys | Windows Credential Manager (`claudeline:<provider>`) | Keychain (service `claudeline`) |

claudeline has no telemetry and no server of its own. Messages go directly to the provider you chose. `/usage` shows your plan limits, when they reset, and Claude Code's estimate of what your replies would cost at API prices (subscriptions aren't charged per reply).

## Uninstall

Windows (PowerShell):

```powershell
Remove-Item -Recurse "$env:LOCALAPPDATA\Programs\claudeline", "$env:APPDATA\claudeline"
```

Then remove the `claudeline init pwsh` line from your PowerShell profile (`notepad $PROFILE`) if you added it.

macOS:

```sh
rm ~/.local/bin/claudeline
rm -rf ~/.config/claudeline ~/Library/Caches/claudeline
```

Then delete the `claudeline` line from `~/.zshrc` if you added the prompt.
