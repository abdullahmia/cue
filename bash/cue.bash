# bash/cue.bash - Bash support for cue (Linux, macOS, WSL, Git Bash)

if [[ -z "${BASH_VERSION:-}" ]]; then
  return 0 2>/dev/null || exit 0
fi

export CUE_VERSION="0.3.2"
export CUE_PLUGIN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -z "${CUE_HOME:-}" ]]; then
  if [[ -d "$HOME/.cue" && ( -f "$HOME/.cue/.cue_home" || -f "$HOME/.cue/config.json" || ( -d "$HOME/.cue/projects" && -d "$HOME/.cue/cache" ) ) ]]; then
    export CUE_HOME="$HOME/.cue"
  elif [[ -d "$HOME/.cuee" && ( -f "$HOME/.cuee/.cue_home" || -f "$HOME/.cuee/config.json" ) ]]; then
    export CUE_HOME="$HOME/.cuee"
  elif [[ -e "$HOME/.cue" ]]; then
    export CUE_HOME="$HOME/.cuee"
  else
    export CUE_HOME="$HOME/.cue"
  fi
fi

mkdir -p "$CUE_HOME/projects" "$CUE_HOME/cache" "$CUE_HOME/logs" 2>/dev/null
[[ ! -f "$CUE_HOME/.cue_home" ]] && printf 'cue\n' > "$CUE_HOME/.cue_home" 2>/dev/null

_cue_bash_python() {
  if [[ -n "${CUE_PYTHON:-}" ]]; then
    printf '%s\n' "$CUE_PYTHON"
  elif command -v python3 >/dev/null 2>&1; then
    printf 'python3\n'
  elif command -v python >/dev/null 2>&1; then
    printf 'python\n'
  fi
}

cue() {
  local pybin
  pybin="$(_cue_bash_python)"
  [[ -z "$pybin" ]] && { echo "cue: python3 not found" >&2; return 1; }
  if [[ "${1:-}" == "jump" || "${1:-}" == "j" ]]; then
    shift
    local target rc
    target="$(PYTHONPATH="${CUE_PLUGIN_DIR}${PYTHONPATH:+:$PYTHONPATH}" "$pybin" -m engine.cli jump --print-path "$@")"
    rc=$?
    if (( rc == 0 )) && [[ -n "$target" && -d "$target" ]]; then
      cd "$target" || return 1
    fi
    return $rc
  fi
  PYTHONPATH="${CUE_PLUGIN_DIR}${PYTHONPATH:+:$PYTHONPATH}" "$pybin" -m engine.cli "$@"
  local rc=$?
  if (( rc == 0 )) && [[ "${1:-}" == "update" || "${1:-}" == "upgrade" || "${1:-}" == "settings" ]]; then
    local disk_ver=""
    if [[ -f "$CUE_PLUGIN_DIR/engine/__init__.py" ]]; then
      disk_ver="$(grep -Eo '__version__ *= *"[^"]+"' "$CUE_PLUGIN_DIR/engine/__init__.py" 2>/dev/null | head -n 1 | cut -d'"' -f2)"
    fi
    if [[ -n "$disk_ver" && "$disk_ver" != "${CUE_VERSION:-}" ]]; then
      CUE_NO_ONBOARD=1 CUE_NO_UPDATE_CHECK=1 source "$CUE_PLUGIN_DIR/bash/cue.bash"
    fi
  fi
  return $rc
}

_CUE_BASH_LAST_DIR=""
_CUE_BASH_LAST_HIST=""
_CUE_BASH_SESS_LINES=()

_cue_bash_resolve_root() {
  local cur home_real
  cur="$(cd "$1" 2>/dev/null && pwd -P)" || cur="$1"
  home_real="$(cd "$HOME" 2>/dev/null && pwd -P)" || home_real="$HOME"
  local walk="$cur"
  while [[ -n "$walk" && "$walk" != "/" && "$walk" != "$home_real" ]]; do
    if [[ -e "$walk/.git" ]]; then
      printf '%s\n' "$walk"
      return 0
    fi
    walk="${walk%/*}"
    [[ -z "$walk" ]] && walk="/"
  done
  printf '%s\n' "$cur"
}

_cue_bash_session_record() {
  local dir="$1" cmd="$2" code="$3"
  local clean="${cmd//$'\n'/ }"
  clean="${clean//$'\t'/ }"
  [[ -z "$clean" || "$clean" == "cue" || "$clean" == cue\ * ]] && return 0
  if [[ "$clean" =~ sk-or-v1-|sk-[A-Za-z0-9_-]{20,}|AIza[A-Za-z0-9_-]{20,}|gsk_[A-Za-z0-9_-]{20,}|ghp_[A-Za-z0-9]{20,} ]]; then
    return 0
  fi
  local root="$(_cue_bash_resolve_root "$dir")"
  local entry="${root}"$'\t'"${clean}"$'\t'"${code}"
  local -a next=("$entry")
  local item prefix="${root}"$'\t'"${clean}"$'\t'
  for item in "${_CUE_BASH_SESS_LINES[@]}"; do
    [[ "$item" == "$prefix"* ]] && continue
    next+=("$item")
    (( ${#next[@]} >= 150 )) && break
  done
  _CUE_BASH_SESS_LINES=("${next[@]}")
}

_cue_bash_prompt_hook() {
  local last_exit=$?
  local pybin
  pybin="$(_cue_bash_python)"
  [[ -z "$pybin" ]] && return 0

  # Detect directory change & analyze silently in background
  if [[ "$PWD" != "$_CUE_BASH_LAST_DIR" ]]; then
    _CUE_BASH_LAST_DIR="$PWD"
    (
      PYTHONPATH="${CUE_PLUGIN_DIR}${PYTHONPATH:+:$PYTHONPATH}" "$pybin" -m engine.cli analyze --dir "$PWD" --quiet >/dev/null 2>&1
    ) &
    disown 2>/dev/null || true
  fi

  # Capture last executed command from history
  local hist_entry cmd
  hist_entry="$(HISTTIMEFORMAT='' history 1 2>/dev/null)"
  cmd="${hist_entry#*[0-9]  }"
  cmd="${cmd#"${cmd%%[![:space:]]*}"}"

  if [[ -n "$cmd" && "$hist_entry" != "$_CUE_BASH_LAST_HIST" ]]; then
    _CUE_BASH_LAST_HIST="$hist_entry"
    if [[ "$cmd" != cue* ]]; then
      _cue_bash_session_record "$PWD" "$cmd" "$last_exit"
      if (( last_exit != 0 && last_exit != 130 )); then
        PYTHONPATH="${CUE_PLUGIN_DIR}${PYTHONPATH:+:$PYTHONPATH}" "$pybin" -m engine.cli record --dir "$PWD" --exit-code "$last_exit" --no-ai -- "$cmd" >/dev/null 2>&1
        PYTHONPATH="${CUE_PLUGIN_DIR}${PYTHONPATH:+:$PYTHONPATH}" "$pybin" -m engine.cli fix --dir "$PWD" --exit-code "$last_exit" --no-ai "$cmd" 2>/dev/null
      else
        (
          PYTHONPATH="${CUE_PLUGIN_DIR}${PYTHONPATH:+:$PYTHONPATH}" "$pybin" -m engine.cli record --dir "$PWD" --exit-code "$last_exit" --no-ai -- "$cmd" >/dev/null 2>&1
        ) &
        disown 2>/dev/null || true
      fi
    fi
  fi
}

_cue_bash_dropdown() {
  local pybin
  pybin="$(_cue_bash_python)"
  [[ -z "$pybin" ]] && return 0

  local sess_blob=""
  local cur_root
  cur_root="$(_cue_bash_resolve_root "$PWD")"
  local item
  for item in "${_CUE_BASH_SESS_LINES[@]}"; do
    if [[ "$item" == "${cur_root}"$'\t'* ]]; then
      sess_blob+="${item#*$'\t'}"$'\n'
    fi
  done

  local selected
  selected="$(CUE_BASH_SESS="$sess_blob" PYTHONPATH="${CUE_PLUGIN_DIR}${PYTHONPATH:+:$PYTHONPATH}" "$pybin" -c '
import os, sys, termios, time, tty
from pathlib import Path
from engine.config import load_config
from engine.context_manager import ContextManager, resolve_project_root
from engine.suggester import build_ranked_suggestions

cfg = load_config()
cm = ContextManager(config=cfg)
root = resolve_project_root(os.getcwd())
ctx = cm.load_project(os.getcwd())
proj_name = ctx.get("name") or root.name or str(root)
existing_cmds = {str(e.get("cmd", "")) for e in ctx.get("recent_commands", []) if isinstance(e, dict)}
now = int(time.time())
for raw_line in reversed(os.environ.get("CUE_BASH_SESS", "").splitlines()):
    if "\t" not in raw_line:
        continue
    scmd, scode = raw_line.split("\t", 1)
    if scmd and scmd not in existing_cmds:
        existing_cmds.add(scmd)
        try:
            ec = int(scode)
        except ValueError:
            ec = 0
        ctx.setdefault("recent_commands", []).append({"cmd": scmd, "exit_code": ec, "ts": now, "count": 1})
query = sys.argv[1] if len(sys.argv) > 1 else ""
items = build_ranked_suggestions(ctx, partial_input=query, limit=12, ai_enabled=bool(cfg.get("ai_suggestions_enabled", False)))
if not items:
    sys.exit(0)

if not sys.stdin.isatty():
    sys.exit(0)

fd = sys.stdin.fileno()
old = termios.tcgetattr(fd)
idx = 0
visible = items[:8]
out = sys.stderr
hdr = f"╭─ ✦ cue · {proj_name[:18]} · ↑/↓ select · Enter fill · Esc cancel ─────────╮"[:72]

def render():
    out.write(f"\r\n\033[38;5;240m{hdr}\033[0m\r\n")
    for i, it in enumerate(visible):
        ptr = "❯" if i == idx else " "
        src = it["source"].upper()[:3]
        cmd = it["cmd"][:36]
        rsn = it["reason"][:24]
        if i == idx:
            out.write(f"\033[48;5;24;38;5;255;1m {ptr} [{src}] {cmd:<36} {rsn:<24} \033[0m\r\n")
        else:
            out.write(f" {ptr} \033[38;5;45m[{src}]\033[0m \033[1m{cmd:<36}\033[0m \033[2m{rsn:<24}\033[0m\r\n")
    out.write("\033[38;5;240m╰────────────────────────────────────────────────────────────────────╯\033[0m")
    out.flush()

def clear_lines(n):
    out.write(f"\033[{n}A\r\033[J")
    out.flush()

lines_drawn = len(visible) + 2
try:
    tty.setraw(fd)
    render()
    while True:
        ch = os.read(fd, 3)
        if ch in (b"\r", b"\n"):
            clear_lines(lines_drawn)
            print(visible[idx]["cmd"])
            break
        if ch in (b"\x1b", b"\x03", b"\x07"):
            clear_lines(lines_drawn)
            break
        if ch in (b"\x1b[A", b"\x1bOA"):
            idx = (idx - 1) % len(visible)
            clear_lines(lines_drawn)
            render()
        elif ch in (b"\x1b[B", b"\x1bOB"):
            idx = (idx + 1) % len(visible)
            clear_lines(lines_drawn)
            render()
finally:
    termios.tcsetattr(fd, termios.TCSADRAIN, old)
' "${READLINE_LINE:-}" 2>/dev/tty)"

  if [[ -n "$selected" ]]; then
    READLINE_LINE="$selected"
    READLINE_POINT=${#READLINE_LINE}
  fi
}

_cue_bash_maybe_check_update() {
  [[ $- == *i* && -t 0 && -t 1 ]] || return 0
  [[ "${CUE_NO_UPDATE_CHECK:-0}" == "1" ]] && return 0
  local pybin
  pybin="$(_cue_bash_python)"
  [[ -z "$pybin" ]] && return 0

  local cfg_file="$CUE_HOME/config.json"
  if [[ -f "$cfg_file" ]] && grep -Eq '"auto_update_check"[[:space:]]*:[[:space:]]*false' "$cfg_file"; then
    return 0
  fi

  local up_file="$CUE_HOME/cache/update_check.json"
  if [[ ! -f "$up_file" ]]; then
    (PYTHONPATH="${CUE_PLUGIN_DIR}${PYTHONPATH:+:$PYTHONPATH}" "$pybin" -m engine.cli update --check --background >/dev/null 2>&1) &
    disown 2>/dev/null || true
    return 0
  fi

  local status_line
  status_line="$(PYTHONPATH="${CUE_PLUGIN_DIR}${PYTHONPATH:+:$PYTHONPATH}" "$pybin" -c '
from engine.updater import get_cached_update_status
st = get_cached_update_status()
print(f"{int(st[\"stale\"])}|{int(st[\"should_prompt\"])}|{st[\"current_version\"]}|{st[\"latest_version\"]}")
' 2>/dev/null)" || return 0

  local stale prompt_flag cur_ver lat_ver
  IFS='|' read -r stale prompt_flag cur_ver lat_ver <<< "$status_line"
  if [[ "$stale" == "1" ]]; then
    (PYTHONPATH="${CUE_PLUGIN_DIR}${PYTHONPATH:+:$PYTHONPATH}" "$pybin" -m engine.cli update --check --background >/dev/null 2>&1) &
    disown 2>/dev/null || true
  fi
  if [[ "$prompt_flag" == "1" ]]; then
    printf '\n★ cue: Update available (v%s -> v%s). Do you want to update now (y/N): ' "$cur_ver" "$lat_ver"
    local reply=""
    read -r reply
    PYTHONPATH="${CUE_PLUGIN_DIR}${PYTHONPATH:+:$PYTHONPATH}" "$pybin" -m engine.cli update --mark-prompted "$lat_ver" >/dev/null 2>&1 || true
    if [[ "$reply" == [yY] || "$reply" == [yY][eE][sS] ]]; then
      if PYTHONPATH="${CUE_PLUGIN_DIR}${PYTHONPATH:+:$PYTHONPATH}" "$pybin" -m engine.cli update --yes --force; then
        CUE_NO_ONBOARD=1 CUE_NO_UPDATE_CHECK=1 source "$CUE_PLUGIN_DIR/bash/cue.bash"
      fi
    else
      printf '  Skipped. Run `cue update` anytime.\n'
    fi
  fi
}

if [[ $- == *i* ]]; then
  if [[ ! -f "$CUE_HOME/config.json" && -f "$HOME/.tawh/config.json" ]]; then
    cue status >/dev/null 2>&1 || true
  fi
  if [[ "${CUE_NO_ONBOARD:-0}" != "1" && ! -f "$CUE_HOME/config.json" ]]; then
    cue onboard
  fi
  _cue_bash_maybe_check_update
  if [[ ";${PROMPT_COMMAND:-};" != *";_cue_bash_prompt_hook;"* ]]; then
    PROMPT_COMMAND="_cue_bash_prompt_hook${PROMPT_COMMAND:+; $PROMPT_COMMAND}"
  fi
  bind -x '"\C-@":_cue_bash_dropdown' 2>/dev/null || true
  bind -x '"\e/":_cue_bash_dropdown' 2>/dev/null || true
fi
