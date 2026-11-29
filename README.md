# claudeline

A terminal coding agent for macOS. Use Claude with your own Claude Pro/Max subscription (through Claude Code, no API key), or OpenAI, Google Gemini and OpenRouter with your own API keys.

## Platforms

**macOS only** (13 or newer, Apple Silicon or Intel). claudeline uses the macOS Keychain, Finder and Terminal APIs, so the install command stops with a message on Linux and Windows.

## Requirements

- macOS 13+
- Xcode Command Line Tools: `xcode-select --install`
- Claude Code (for the Claude provider): `curl -fsSL https://claude.ai/install.sh | bash`
- Optional: Homebrew (installs the Nerd Font used by the prompt)

## Install

Paste this into Terminal:

```sh
curl -fsSL https://raw.githubusercontent.com/kuestasp/claudeline/main/get.sh | zsh
```

Or clone it yourself:

```sh
git clone https://github.com/kuestasp/claudeline.git
cd claudeline && ./install.sh
```

The installer builds from source, installs `claudeline` to `~/.local/bin`, installs the MesloLGS Nerd Font, and asks before changing your shell prompt. Run the same command again to update.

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
| `/model` | pick any model from any provider you're signed in to |
| `/projects` | choose a folder in Finder (offers to create AGENTS.md) or reopen a saved one |
| `/init` | write AGENTS.md for the current folder |
| `/system edit` | your own system prompt, used with every model |
| `/login`, `/logout` | manage accounts |
| `/retry` | resend your last message in a fresh conversation |
| `/yolo` | let tools run without asking |

Other commands: `claudeline status` (account, plan limits, usage), `claudeline --help`.

## Your own API endpoint

Any OpenAI-compatible API (a proxy, a self-hosted server, another vendor) can be added on your machine:

```sh
claudeline provider add myproxy https://example.com/v1 model-a model-b
```

It asks for the API key (hidden) and stores it in your Keychain. The endpoint lives in `~/.config/claudeline/providers.json` on your Mac only. Inside claudeline use `/provider add`. The listed models are always offered, and anything the endpoint's `/models` returns is added. `claudeline provider remove myproxy` deletes it and its key.

## Where data is stored

Everything stays on your Mac:

- `~/.config/claudeline/`: settings, saved projects, SYSTEM.md, claudeline's Claude login
- macOS Keychain: API keys (service `claudeline`)
- `~/Library/Caches/claudeline/`: cached plan-limit status

claudeline has no telemetry and no server of its own. Messages go directly to the provider you chose.

## Uninstall

```sh
rm ~/.local/bin/claudeline
rm -rf ~/.config/claudeline ~/Library/Caches/claudeline
```

Then delete the `claudeline` line from `~/.zshrc` if you added the prompt.
