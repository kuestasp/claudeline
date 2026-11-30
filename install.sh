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

step "Font (MesloLGS Nerd Font, for the prompt icons)"
# Downloaded straight from the Nerd Fonts project (pinned release), no Homebrew needed.
FONT_BASE="https://raw.githubusercontent.com/ryanoasis/nerd-fonts/v3.5.1/patched-fonts/Meslo/S"
FONT_DIR="$HOME/Library/Fonts"
if [[ -f "$FONT_DIR/MesloLGSNerdFont-Regular.ttf" || -f "/Library/Fonts/MesloLGSNerdFont-Regular.ttf" ]]; then
  echo "  already installed"
else
  mkdir -p "$FONT_DIR"
  for style in Regular Bold Italic BoldItalic; do
    curl -fsSL "$FONT_BASE/MesloLGSNerdFont-$style.ttf" -o "$FONT_DIR/MesloLGSNerdFont-$style.ttf" \
      || { echo "  couldn't download the font — the prompt works without icons via CLAUDELINE_ASCII=1"; break; }
  done
  [[ -f "$FONT_DIR/MesloLGSNerdFont-Regular.ttf" ]] && echo "  installed to ~/Library/Fonts"
fi

# Terminal.app: switch every profile to the font so icons render right away.
if [[ "${TERM_PROGRAM:-}" == "Apple_Terminal" && -f "$FONT_DIR/MesloLGSNerdFont-Regular.ttf" ]]; then
  if osascript -e 'tell application "Terminal"' -e 'repeat with s in settings sets' \
               -e 'set font name of s to "MesloLGSNF-Regular"' -e 'end repeat' -e 'end tell' >/dev/null 2>&1; then
    echo "  Terminal.app profiles now use MesloLGS Nerd Font"
  fi
elif [[ "${TERM_PROGRAM:-}" == "iTerm.app" ]]; then
  echo "  iTerm2: Settings → Profiles → Text → Font → MesloLGS Nerd Font"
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
  elif [[ -z "${CLAUDELINE_NONINTERACTIVE:-}" ]] && { : < /dev/tty } 2>/dev/null; then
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
    1. Open a new terminal window (the font applies there)
    2. claudeline           open the coding agent — sign in, /connect, /model, type / for commands
       claudeline status    account, limits, usage
       cc                   pick a project and open Claude Code in it
EOF
