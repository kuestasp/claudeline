#!/bin/zsh
# claudeline installer: builds the binary, installs it to ~/.local/bin, installs the
# Nerd Font, and hooks the prompt into ~/.zshrc. Safe to run again (it updates in place).
set -euo pipefail

SRC="$(cd "$(dirname "$0")" && pwd)"
BIN_DIR="$HOME/.local/bin"
ZSHRC="$HOME/.zshrc"
HOOK='eval "$(claudeline init zsh)"'

step() { print -P "%F{173}✻%f %B$1%b"; }
die()  { print -P "%F{196}✗ $1%f" >&2; exit 1; }

step "Checking requirements"
[[ "$(uname)" == Darwin ]] || die "macOS only"
command -v swift >/dev/null || die "Swift not found — run: xcode-select --install"
if ! command -v claude >/dev/null && [[ ! -x "$HOME/.local/bin/claude" ]]; then
  print -P "  %F{214}note:%f Claude Code isn't installed — needed only for the Claude provider:"
  echo "        curl -fsSL https://claude.ai/install.sh | bash"
  echo "        (OpenAI, Gemini and OpenRouter work without it)"
fi

step "Building (release)"
swift build -c release --package-path "$SRC"

step "Installing to $BIN_DIR"
mkdir -p "$BIN_DIR"
install -m 755 "$SRC/.build/release/claudeline" "$BIN_DIR/claudeline"

step "Installing Nerd Font"
if command -v brew >/dev/null; then
  if brew list --cask font-meslo-lg-nerd-font >/dev/null 2>&1; then
    echo "  already installed"
  else
    brew install --cask font-meslo-lg-nerd-font
  fi
else
  echo "  Homebrew not found — install a Nerd Font from https://www.nerdfonts.com, or set CLAUDELINE_ASCII=1"
fi

step "Hooking into $ZSHRC"
touch "$ZSHRC"
if ! grep -q 'export PATH="$HOME/.local/bin:$PATH"' "$ZSHRC" && [[ ":$PATH:" != *":$BIN_DIR:"* ]]; then
  print 'export PATH="$HOME/.local/bin:$PATH"' >> "$ZSHRC"
fi
if grep -qF "$HOOK" "$ZSHRC"; then
  echo "  prompt already installed"
else
  # Asks first: the hook replaces the user's shell prompt. Reads from the terminal even when the
  # installer itself is piped in (curl … | zsh); skips the hook if there's no terminal.
  answer=n
  if [[ -t 0 ]]; then
    read "answer?  Install the claudeline powerline prompt + cc command into ~/.zshrc? [y/N] "
  elif { : < /dev/tty } 2>/dev/null; then
    read "answer?  Install the claudeline powerline prompt + cc command into ~/.zshrc? [y/N] " < /dev/tty || answer=n
  fi
  if [[ "$answer" == [yY]* ]]; then
    print "\n# claudeline prompt + cc project picker\n$HOOK" >> "$ZSHRC"
    echo "  added"
  else
    echo "  skipped (add later with: echo '$HOOK' >> ~/.zshrc)"
  fi
fi
# Oh My Posh / Starship / Powerlevel10k also set PROMPT; whichever loads last wins.
if grep -qE 'oh-my-posh init|starship init|powerlevel10k' "$ZSHRC"; then
  print -P "  %F{214}note:%f another prompt theme is in ~/.zshrc — keep the claudeline line below it"
fi

step "Done"
cat <<'EOF'

  Next:
    1. Set your terminal font to "MesloLGS Nerd Font"
         Terminal.app: Settings → Profiles → Text → Font
         iTerm2:       Settings → Profiles → Text → Font
    2. Open a new terminal tab (or run: exec zsh)
    3. claudeline login     sign in with your Claude account
    4. claudeline           open the coding agent (/login, /model, /provider, /help)
       claudeline status    account, limits, usage
       cc                   pick a project and open Claude Code in it
EOF
