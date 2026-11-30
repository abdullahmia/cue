#!/usr/bin/env bash
set -euo pipefail

CUE_REPO_URL="${CUE_REPO_URL:-https://github.com/abdullahmia/cue.git}"
CUE_INSTALL_DIR="${CUE_INSTALL_DIR:-$HOME/.local/share/cue}"

SCRIPT_SRC="${BASH_SOURCE[0]:-}"
CUE_DIR=""
if [[ -n "$SCRIPT_SRC" && -f "$SCRIPT_SRC" ]]; then
  CANDIDATE_DIR="$(cd "$(dirname "$SCRIPT_SRC")" && pwd)"
  if [[ -f "$CANDIDATE_DIR/cue.plugin.zsh" ]]; then
    CUE_DIR="$CANDIDATE_DIR"
  fi
fi

echo ""
echo "✦ Installing cue Terminal Plugin (macOS / Linux)..."

if [[ -z "$CUE_DIR" ]]; then
  if ! command -v git >/dev/null 2>&1; then
    echo "✗ Error: git is required for standalone installation."
    exit 1
  fi
  CUE_DIR="$CUE_INSTALL_DIR"
  mkdir -p "$(dirname "$CUE_DIR")"
  if [[ -d "$CUE_DIR/.git" ]]; then
    echo "  Updating existing repository in $CUE_DIR..."
    git -C "$CUE_DIR" remote set-url origin "$CUE_REPO_URL" >/dev/null 2>&1 || true
    if ! git -C "$CUE_DIR" pull --ff-only >/dev/null 2>&1; then
      git -C "$CUE_DIR" fetch --depth 1 origin main
      git -C "$CUE_DIR" checkout -q -B main origin/main
      git -C "$CUE_DIR" reset --hard origin/main
    fi
  elif [[ -e "$CUE_DIR" ]]; then
    if [[ ! -f "$CUE_DIR/cue.plugin.zsh" ]]; then
      echo "✗ Error: $CUE_DIR already exists and is not a cue installation."
      exit 1
    fi
  else
    echo "  Cloning $CUE_REPO_URL into $CUE_DIR..."
    git clone --depth 1 "$CUE_REPO_URL" "$CUE_DIR"
  fi
fi

chmod +x "$CUE_DIR/bin/cue"
echo "  Plugin directory: $CUE_DIR"

if ! command -v python3 >/dev/null 2>&1; then
  echo "✗ Error: python3 is required."
  exit 1
fi

# Keep ~/.local/bin/cue pointing to the active install so standalone `cue` stays current
mkdir -p "$HOME/.local/bin" 2>/dev/null || true
if [[ -d "$HOME/.local/bin" && -w "$HOME/.local/bin" ]]; then
  ln -sf "$CUE_DIR/bin/cue" "$HOME/.local/bin/cue" 2>/dev/null || true
fi

# Stop any stale background daemon so reloaded shells immediately use the updated version
PYTHONPATH="${CUE_DIR}${PYTHONPATH:+:$PYTHONPATH}" python3 -m engine.cli daemon --stop >/dev/null 2>&1 || true

if command -v zsh >/dev/null 2>&1; then
  ZSHRC="${ZDOTDIR:-$HOME}/.zshrc"
  SOURCE_LINE="source \"$CUE_DIR/cue.plugin.zsh\""

  OMZ_CUSTOM="${ZSH_CUSTOM:-$HOME/.oh-my-zsh/custom}"
  if [[ -d "$HOME/.oh-my-zsh" && -d "$OMZ_CUSTOM/plugins" ]]; then
    TARGET_LINK="$OMZ_CUSTOM/plugins/cue"
    if [[ -L "$TARGET_LINK" || ! -e "$TARGET_LINK" ]]; then
      ln -sfn "$CUE_DIR" "$TARGET_LINK"
      echo "  ✓ Linked into Oh My Zsh custom plugins: $TARGET_LINK"
    fi
  fi

  touch "$ZSHRC"
  # Remove stale legacy tawh.plugin.zsh symlink if present
  if [[ -L "$OMZ_CUSTOM/plugins/tawh" ]]; then
    rm -f "$OMZ_CUSTOM/plugins/tawh"
  fi
  if grep -Fqx "$SOURCE_LINE" "$ZSHRC"; then
    echo "  ✓ Zsh already configured in $ZSHRC"
  else
    if grep -Eq "cue\.plugin\.zsh|tawh\.plugin\.zsh" "$ZSHRC"; then
      (grep -v -E "cue\.plugin\.zsh|tawh\.plugin\.zsh|# (cue|tawh) - Smart AI" "$ZSHRC" > "${ZSHRC}.cue.tmp" || true)
      mv "${ZSHRC}.cue.tmp" "$ZSHRC"
      echo "  ✓ Replaced previous cue plugin path in $ZSHRC"
    fi
    {
      echo ""
      echo "# cue - Smart AI Zsh autocomplete & project history"
      echo "$SOURCE_LINE"
    } >> "$ZSHRC"
    echo "  ✓ Added Zsh plugin source line to $ZSHRC"
  fi
fi

if command -v bash >/dev/null 2>&1; then
  BASHRC="$HOME/.bashrc"
  BASH_SOURCE_LINE="source \"$CUE_DIR/bash/cue.bash\""
  if [[ -f "$BASHRC" ]] || [[ "${SHELL:-}" == */bash ]]; then
    touch "$BASHRC"
    if grep -Fqx "$BASH_SOURCE_LINE" "$BASHRC"; then
      echo "  ✓ Bash already configured in $BASHRC"
    else
      if grep -Eq "bash/cue\.bash|bash/tawh\.bash" "$BASHRC"; then
        (grep -v -E "bash/(cue|tawh)\.bash|# (cue|tawh) - Smart AI" "$BASHRC" > "${BASHRC}.cue.tmp" || true)
        mv "${BASHRC}.cue.tmp" "$BASHRC"
        echo "  ✓ Replaced previous cue Bash path in $BASHRC"
      fi
      {
        echo ""
        echo "# cue - Smart AI Bash autocomplete & error-fix assistant"
        echo "$BASH_SOURCE_LINE"
      } >> "$BASHRC"
      echo "  ✓ Added Bash adapter source line to $BASHRC"
    fi
  fi
fi

echo ""
echo "✓ Installation complete!"
echo "  Reload your shell now: source \"${ZDOTDIR:-$HOME}/.zshrc\"  (or run: exec \$SHELL)"
echo "  AI Suggestions are optional: run \`cue settings\` anytime to connect OpenRouter, ChatGPT, Gemini, Claude, Groq, DeepSeek, or Ollama."
echo ""
