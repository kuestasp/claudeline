#!/bin/zsh
# One-line installer:
#   curl -fsSL https://raw.githubusercontent.com/kuestasp/claudeline/main/get.sh | zsh
# Downloads (or updates) the source into ~/.claudeline-src and runs install.sh.
set -euo pipefail

REPO="https://github.com/kuestasp/claudeline.git"
DEST="$HOME/.claudeline-src"

print -P "%F{173}✻%f %Bclaudeline installer%b"
[[ "$(uname)" == Darwin ]] || { echo "claudeline is macOS only"; exit 1; }
if ! xcode-select -p >/dev/null 2>&1; then
  echo "Xcode Command Line Tools are required. Starting their installer…"
  xcode-select --install || true
  echo "Run this command again when that install has finished."
  exit 1
fi

if [[ -d "$DEST/.git" ]]; then
  git -C "$DEST" pull --ff-only --quiet
else
  rm -rf "$DEST"
  git clone --depth 1 --quiet "$REPO" "$DEST"
fi

exec "$DEST/install.sh"
