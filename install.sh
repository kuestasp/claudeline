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

# fontconfig only matters for X11/Homebrew apps that read it; macOS apps see ~/Library/Fonts directly.
if command -v fc-cache >/dev/null; then fc-cache -f "$FONT_DIR" >/dev/null 2>&1 || true; fi

if [[ -f "$FONT_DIR/MesloLGSNerdFont-Regular.ttf" ]]; then
  # Terminal.app: switch every profile to the font. Automation permission (TCC) can block this,
  # so a refusal prints the manual step instead of failing the install.
  if [[ "${TERM_PROGRAM:-}" == "Apple_Terminal" ]]; then
    if osascript -e 'tell application "Terminal"' -e 'repeat with s in settings sets' \
                 -e 'set font name of s to "MesloLGSNF-Regular"' -e 'end repeat' -e 'end tell' >/dev/null 2>&1; then
      echo "  Terminal.app profiles now use MesloLGS Nerd Font"
    else
      echo "  Terminal.app: Settings → Profiles → Text → Font → Change… → MesloLGS Nerd Font"
    fi
  fi
  # iTerm2: set the font on every profile. Edits go through `defaults export/import` so cfprefsd
  # doesn't overwrite them with its cached copy; a running iTerm2 still needs a restart to show it.
  if defaults read com.googlecode.iterm2 >/dev/null 2>&1; then
    PB=/usr/libexec/PlistBuddy
    ITERM_TMP="$(mktemp -t claudeline-iterm).plist"
    defaults export com.googlecode.iterm2 "$ITERM_TMP"
    cp "$ITERM_TMP" "$HOME/Library/Preferences/com.googlecode.iterm2.claudeline-backup.plist"
    n=0
    while "$PB" -c "Print ':New Bookmarks:$n:Guid'" "$ITERM_TMP" >/dev/null 2>&1; do
      size=$("$PB" -c "Print ':New Bookmarks:$n:Normal Font'" "$ITERM_TMP" 2>/dev/null | awk '{print $NF}' || true)
      [[ "$size" == <-> ]] || size=13
      "$PB" -c "Set ':New Bookmarks:$n:Normal Font' MesloLGSNF-Regular $size" "$ITERM_TMP" 2>/dev/null \
        || "$PB" -c "Add ':New Bookmarks:$n:Normal Font' string MesloLGSNF-Regular $size" "$ITERM_TMP"
      n=$((n + 1))
    done
    if (( n > 0 )) && defaults import com.googlecode.iterm2 "$ITERM_TMP"; then
      echo "  iTerm2: $n profile(s) set to MesloLGS Nerd Font (restart iTerm2; backup: ~/Library/Preferences/com.googlecode.iterm2.claudeline-backup.plist)"
    else
      echo "  iTerm2: Settings → Profiles → Text → Font → MesloLGS Nerd Font"
    fi
    rm -f "$ITERM_TMP"
  fi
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
