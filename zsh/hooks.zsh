# cue Zsh lifecycle hooks (chpwd, preexec, precmd) and non-blocking async worker

zmodload zsh/system 2>/dev/null

typeset -g _CUE_PLUGIN_DIR="${CUE_PLUGIN_DIR}"
typeset -g _CUE_HOME="${CUE_HOME:-$HOME/.cue}"
typeset -g _CUE_NOTIFY_FD=""
typeset -g _CUE_FIFO=""
typeset -g _CUE_DEBOUNCE_PID=0
typeset -g _CUE_LAST_CMD=""
typeset -g _CUE_CMD_DIR=""
typeset -g _CUE_GEN=0

# Error-fix & post-fix retry ghost-text state
typeset -gi _CUE_AUTO_SHOW_FIX=0
typeset -gi _CUE_AUTO_SHOW_RETRY=0
typeset -gi _CUE_LAST_ERR_CODE=0
typeset -g _CUE_LAST_ERR_CMD=""
typeset -g _CUE_PENDING_RETRY_CMD=""
typeset -g _CUE_RETRY_CMD=""

# In-memory suggestion arrays for zero-latency ZLE rendering
typeset -ga _CUE_PROJ_SRCS
typeset -ga _CUE_PROJ_CMDS
typeset -ga _CUE_PROJ_REASONS
typeset -ga _CUE_SESS_ROOTS
typeset -ga _CUE_SESS_CMDS
typeset -ga _CUE_SESS_REASONS
typeset -g _CUE_ACTIVE_ROOT=""
typeset -g _CUE_ACTIVE_PROJECT=""
typeset -g _CUE_LOADED_DIR=""
typeset -g _CUE_ACTIVE_STACK=""
typeset -g _CUE_ACTIVE_MODEL=""
typeset -g _CUE_CURRENT_PID=""
typeset -gi _CUE_AI_ENABLED=0
typeset -gi _CUE_PROMPT_MODE=0
typeset -gi _CUE_SAFETY_GUARD=1
typeset -gi _CUE_POST_INIT_BOUND=0

function _cue_ensure_notify_pipe() {
  [[ -n "$_CUE_NOTIFY_FD" ]] && return 0
  local cache_dir="${CUE_HOME:-$HOME/.cue}/cache"
  mkdir -p "$cache_dir" 2>/dev/null || return 1
  _CUE_FIFO="$cache_dir/notify_$$.fifo"
  rm -f "$_CUE_FIFO" 2>/dev/null
  mkfifo "$_CUE_FIFO" 2>/dev/null || return 1
  exec {_CUE_NOTIFY_FD}<>"$_CUE_FIFO"
  zle -F "$_CUE_NOTIFY_FD" _cue_on_async_notify 2>/dev/null
}

function _cue_cleanup_notify_pipe() {
  if [[ -n "$_CUE_NOTIFY_FD" ]]; then
    zle -F "$_CUE_NOTIFY_FD" 2>/dev/null
    exec {_CUE_NOTIFY_FD}>&- 2>/dev/null
    _CUE_NOTIFY_FD=""
  fi
  [[ -n "$_CUE_FIFO" ]] && rm -f "$_CUE_FIFO" 2>/dev/null
}

function _cue_resolve_git_root() {
  local raw="$1"
  local dir="${raw:A}"
  [[ -z "$dir" ]] && dir="$raw"
  local home_real="${HOME:A}"
  [[ -z "$home_real" ]] && home_real="$HOME"
  local cur="$dir"
  while [[ -n "$cur" && "$cur" != "/" && "$cur" != "$home_real" ]]; do
    if [[ -e "$cur/.git" ]]; then
      print -r -- "$cur"
      return 0
    fi
    local parent="${cur:h}"
    [[ "$parent" == "$cur" ]] && break
    cur="$parent"
  done
  print -r -- "$dir"
}

function _cue_is_sensitive_cmd() {
  local c="$1"
  local lc="${(L)c}"
  [[ "$c" =~ 'sk-or-v1-[A-Za-z0-9_-]+' ]] && return 0
  [[ "$c" =~ 'sk-[A-Za-z0-9_-]{20,}' ]] && return 0
  [[ "$c" =~ 'AIza[A-Za-z0-9_-]{20,}' ]] && return 0
  [[ "$c" =~ 'gsk_[A-Za-z0-9_-]{20,}' ]] && return 0
  [[ "$c" =~ 'ghp_[A-Za-z0-9]{20,}' ]] && return 0
  [[ "$lc" =~ 'bearer[[:space:]]+[a-z0-9._-]{16,}' ]] && return 0
  [[ "$lc" =~ '\b(api[_-]?key|secret|token|password|passwd|auth)[[:space:]]*=' ]] && return 0
  return 1
}

function _cue_session_record_cmd() {
  local cmd_dir="$1"
  local raw_cmd="$2"
  local exit_code="${3:-0}"
  local cmd="${raw_cmd//$'\n'/ }"
  cmd="${cmd#"${cmd%%[![:space:]]*}"}"
  cmd="${cmd%"${cmd##*[![:space:]]}"}"
  [[ -z "$cmd" || ${#cmd} -gt 1000 ]] && return 0
  [[ "$cmd" == "cue" || "$cmd" == cue\ * ]] && return 0
  _cue_is_sensitive_cmd "$cmd" && return 0

  local root="$(_cue_resolve_git_root "$cmd_dir")"
  local reason="✓ just now (session)"
  (( exit_code != 0 )) && reason="✗${exit_code} just now (session)"

  local -a next_r next_c next_rsn
  next_r=("$root")
  next_c=("$cmd")
  next_rsn=("$reason")

  local -i i n=${#_CUE_SESS_CMDS}
  for (( i=1; i<=n; i++ )); do
    if [[ "${_CUE_SESS_ROOTS[$i]}" == "$root" && "${_CUE_SESS_CMDS[$i]}" == "$cmd" ]]; then
      continue
    fi
    next_r+=("${_CUE_SESS_ROOTS[$i]}")
    next_c+=("${_CUE_SESS_CMDS[$i]}")
    next_rsn+=("${_CUE_SESS_REASONS[$i]}")
    (( ${#next_c} >= 200 )) && break
  done

  _CUE_SESS_ROOTS=("${next_r[@]}")
  _CUE_SESS_CMDS=("${next_c[@]}")
  _CUE_SESS_REASONS=("${next_rsn[@]}")
}

function _cue_load_dir_cache() {
  local dir="${1:-$PWD}"
  local abs_dir="${dir:A}"
  [[ -z "$abs_dir" ]] && abs_dir="$dir"
  local root="$(_cue_resolve_git_root "$dir")"
  local prev_root="$_CUE_ACTIVE_ROOT"
  local cache_dir="${CUE_HOME:-$HOME/.cue}/cache"
  local projects_dir="${CUE_HOME:-$HOME/.cue}/projects"
  local state_file="${CUE_HOME:-$HOME/.cue}/state.json"

  _CUE_PROJ_SRCS=()
  _CUE_PROJ_CMDS=()
  _CUE_PROJ_REASONS=()
  _CUE_ACTIVE_STACK=""
  _CUE_CURRENT_PID=""
  _CUE_ACTIVE_ROOT="$root"
  _CUE_LOADED_DIR="$dir"
  if [[ "$root" == "/" ]]; then
    _CUE_ACTIVE_PROJECT="/"
  else
    _CUE_ACTIVE_PROJECT="${root:t}"
  fi

  if [[ -n "$prev_root" && "$prev_root" != "$root" ]]; then
    _CUE_MENU_OPEN=0
    _CUE_MENU_INDEX=-1
    _CUE_MENU_SCROLL=0
    _CUE_GHOST_CMD=""
    _CUE_GHOST_HINT=""
    _CUE_SAFETY_ARMED_CMD=""
    _CUE_SLOT_ACTIVE=0
  fi

  # 1. Look up existing project context in ~/.cue via dir_map.tsv (exact root match first)
  local pid="" fallback_pid="" fallback_stack=""
  local dir_map="$cache_dir/dir_map.tsv"
  if [[ -f "$dir_map" ]]; then
    while IFS=$'\t' read -r mpath mpid mstack; do
      if [[ "$mpath" == "$root" ]]; then
        pid="$mpid"
        _CUE_ACTIVE_STACK="$mstack"
        break
      elif [[ -z "$fallback_pid" && ( "$mpath" == "$abs_dir" || "$mpath" == "$dir" ) ]]; then
        fallback_pid="$mpid"
        fallback_stack="$mstack"
      fi
    done < "$dir_map"
    if [[ -z "$pid" && -n "$fallback_pid" ]]; then
      pid="$fallback_pid"
      _CUE_ACTIVE_STACK="$fallback_stack"
    fi
  fi

  # 2. Fallback: check ~/.cue/projects/index.json if dir_map.tsv didn't have it yet
  if [[ -z "$pid" && -f "$projects_dir/index.json" ]]; then
    local pybin="$(_cue_python)"
    if [[ -n "$pybin" ]]; then
      local found_line
      found_line="$("$pybin" -c '
import json, sys
from pathlib import Path
idx_path = Path(sys.argv[1])
root, abs_cur, cur = sys.argv[2], sys.argv[3], sys.argv[4]
try:
    data = json.loads(idx_path.read_text("utf-8"))
except Exception:
    sys.exit(0)
for target in (root, abs_cur, cur):
    for pid, info in data.items():
        if info.get("project_path") == target:
            stacks = ", ".join(info.get("stacks", [])[:3])
            print(f"{pid}\t{stacks}")
            sys.exit(0)
' "$projects_dir/index.json" "$root" "$abs_dir" "$dir" 2>/dev/null)"
      if [[ -n "$found_line" ]]; then
        pid="${found_line%%$'\t'*}"
        _CUE_ACTIVE_STACK="${found_line#*$'\t'}"
      fi
    fi
  fi

  # Read active_model from state.json (or fallback to preferred_model in config.json)
  local cfg_file="${CUE_HOME:-$HOME/.cue}/config.json"
  if [[ -f "$state_file" ]]; then
    local state_raw="$(<"$state_file")"
    if [[ "$state_raw" =~ '"active_model"[[:space:]]*:[[:space:]]*"([^"]+)"' ]]; then
      local raw_model="${match[1]}"
      _CUE_ACTIVE_MODEL="${raw_model##*/}"
    fi
  fi
  if [[ -z "$_CUE_ACTIVE_MODEL" && -f "$cfg_file" ]]; then
    local cfg_raw="$(<"$cfg_file")"
    if [[ "$cfg_raw" =~ '"preferred_model"[[:space:]]*:[[:space:]]*"([^"]+)"' ]]; then
      local pref_model="${match[1]}"
      _CUE_ACTIVE_MODEL="${pref_model##*/}"
    fi
  fi
  _CUE_AI_ENABLED=0
  _CUE_PROMPT_MODE=0
  _CUE_SAFETY_GUARD=1
  if [[ -f "$cfg_file" ]]; then
    local cfg_pm_raw="$(<"$cfg_file")"
    if [[ "$cfg_pm_raw" =~ '"ai_suggestions_enabled"[[:space:]]*:[[:space:]]*true' ]]; then
      _CUE_AI_ENABLED=1
    fi
    if [[ "$cfg_pm_raw" =~ '"prompt_mode"[[:space:]]*:[[:space:]]*true' ]]; then
      _CUE_PROMPT_MODE=1
    fi
    if [[ "$cfg_pm_raw" =~ '"safety_guard"[[:space:]]*:[[:space:]]*false' ]]; then
      _CUE_SAFETY_GUARD=0
    fi
  fi
  if (( ! _CUE_AI_ENABLED )); then
    _CUE_ACTIVE_MODEL="local"
  fi

  # Ensure TSV cache exists if project JSON exists in ~/.cue/projects
  if [[ -n "$pid" && ! -f "$cache_dir/proj_${pid}.tsv" && -f "$projects_dir/${pid}.json" ]]; then
    local pybin="$(_cue_python)"
    [[ -n "$pybin" ]] && PYTHONPATH="${CUE_PLUGIN_DIR}${PYTHONPATH:+:$PYTHONPATH}" "$pybin" -m engine.cli suggest --dir "$dir" --json >/dev/null 2>&1
  fi

  if [[ -n "$pid" && -f "$cache_dir/proj_${pid}.tsv" ]]; then
    _CUE_CURRENT_PID="$pid"
    local src cmd reason
    while IFS=$'\t' read -r src cmd reason; do
      [[ -z "$cmd" ]] && continue
      _CUE_PROJ_SRCS+=("$src")
      _CUE_PROJ_CMDS+=("$cmd")
      _CUE_PROJ_REASONS+=("$reason")
    done < "$cache_dir/proj_${pid}.tsv"
  fi
}

function _cue_update_dir_map() {
  local json_payload="$1"
  local dir="$2"
  local cache_dir="${CUE_HOME:-$HOME/.cue}/cache"
  local dir_map="$cache_dir/dir_map.tsv"
  local root="$(_cue_resolve_git_root "$dir")"
  local pid="" stacks=""
  if [[ "$json_payload" =~ '"project_id"[[:space:]]*:[[:space:]]*"([^"]+)"' ]]; then
    pid="${match[1]}"
  fi
  if [[ "$json_payload" =~ '"stacks"[[:space:]]*:[[:space:]]*\[([^\]]*)\]' ]]; then
    stacks="${match[1]//\"/}"
    stacks="${stacks//, /, }"
  fi
  [[ -z "$pid" ]] && return 0

  local tmp="$dir_map.tmp.${sysparams[pid]:-$$}.${RANDOM}"
  if [[ -f "$dir_map" ]]; then
    grep -v -F -- "${root}"$'\t' "$dir_map" > "$tmp" 2>/dev/null || true
  fi
  print -r -- "${root}"$'\t'"${pid}"$'\t'"${stacks}" >> "$tmp"
  mv -f "$tmp" "$dir_map" 2>/dev/null
}

function _cue_spawn_analyze() {
  setopt LOCAL_OPTIONS NO_BG_NICE
  local target_dir="${1:-$PWD}"
  local pybin="$(_cue_python)"
  [[ -z "$pybin" ]] && return 0
  _cue_ensure_notify_pipe || true

  local fifo="$_CUE_FIFO"
  local plugin_dir="$CUE_PLUGIN_DIR"
  (
    local out
    out="$(PYTHONPATH="${plugin_dir}${PYTHONPATH:+:$PYTHONPATH}" "$pybin" -m engine.cli analyze --dir "$target_dir" --json 2>/dev/null)"
    if [[ -n "$out" && -p "$fifo" ]]; then
      _cue_update_dir_map "$out" "$target_dir"
      print -r -- "analyze:$target_dir" > "$fifo" 2>/dev/null
    fi
  ) &!
}

function _cue_schedule_ai_suggest() {
  setopt LOCAL_OPTIONS NO_BG_NICE
  (( ! _CUE_AI_ENABLED )) && return 0
  local query="$1"
  local target_dir="$PWD"
  local pybin="$(_cue_python)"
  [[ -z "$pybin" ]] && return 0

  if (( _CUE_DEBOUNCE_PID > 0 )); then
    kill "$_CUE_DEBOUNCE_PID" 2>/dev/null
    _CUE_DEBOUNCE_PID=0
  fi

  (( _CUE_GEN++ ))
  local my_gen=$_CUE_GEN
  _cue_ensure_notify_pipe || return 0
  local fifo="$_CUE_FIFO"
  local plugin_dir="$CUE_PLUGIN_DIR"

  local suggest_mode="complete"

  (
    sleep 0.75
    PYTHONPATH="${plugin_dir}${PYTHONPATH:+:$PYTHONPATH}" "$pybin" -m engine.cli suggest --dir "$target_dir" --input "$query" --mode "$suggest_mode" --live --json >/dev/null 2>&1
    [[ -p "$fifo" ]] && print -r -- "suggest:${my_gen}:${target_dir}" > "$fifo" 2>/dev/null
  ) &!
  _CUE_DEBOUNCE_PID=$!
}

function _cue_on_async_notify() {
  local fd="$1"
  local line=""
  while IFS= read -r -t 0 -u "$fd" line 2>/dev/null; do
    :
  done
  _cue_load_dir_cache "$PWD"
  if zle; then
    zle _cue_async_redraw 2>/dev/null || true
  fi
}

function _cue_chpwd_hook() {
  _CUE_AUTO_SHOW_FIX=0
  _CUE_AUTO_SHOW_RETRY=0
  _CUE_LAST_ERR_CODE=0
  _CUE_LAST_ERR_CMD=""
  _CUE_PENDING_RETRY_CMD=""
  _CUE_RETRY_CMD=""
  _cue_load_dir_cache "$PWD"
  _cue_spawn_analyze "$PWD"
}

function _cue_preexec_hook() {
  _CUE_LAST_CMD="$1"
  _CUE_CMD_DIR="$PWD"
}

function _cue_precmd_hook() {
  setopt LOCAL_OPTIONS NO_BG_NICE
  local last_exit=$?
  _cue_ensure_notify_pipe

  # Ensure session cache matches current directory even if a wrapper changed $PWD without triggering chpwd
  if [[ "$PWD" != "$_CUE_LOADED_DIR" ]]; then
    _cue_chpwd_hook
  fi

  # Guard against plugins loaded later (e.g., zsh-autosuggestions, bindkey -e, compinit, fzf) overriding cue widgets/keys
  if (( $+functions[_zsh_autosuggest_disable] )); then
    _zsh_autosuggest_disable 2>/dev/null
  fi
  if (( ! _CUE_POST_INIT_BOUND )) || { [[ "${widgets[self-insert]}" != "user:_cue_self_insert" && "${widgets[self-insert]}" != *"_zsh_highlight_widget"* ]] } || [[ "$(bindkey -M main '^I' 2>/dev/null)" != *"_cue_tab_accept" ]]; then
    _CUE_POST_INIT_BOUND=1
    _cue_register_widgets_and_keys 2>/dev/null
  fi

  if [[ -n "$_CUE_LAST_CMD" ]]; then
    local cmd_to_save="$_CUE_LAST_CMD"
    local cmd_dir="${_CUE_CMD_DIR:-$PWD}"
    _CUE_LAST_CMD=""
    _CUE_CMD_DIR=""
    _cue_session_record_cmd "$cmd_dir" "$cmd_to_save" "$last_exit"
    local pybin="$(_cue_python)"
    local plugin_dir="$CUE_PLUGIN_DIR"

    if (( last_exit != 0 && last_exit != 130 )) && [[ "$cmd_to_save" != cue* ]]; then
      _CUE_LAST_ERR_CODE=$last_exit
      _CUE_LAST_ERR_CMD="$cmd_to_save"
      _CUE_PENDING_RETRY_CMD="$cmd_to_save"
      _CUE_AUTO_SHOW_RETRY=0
      _CUE_RETRY_CMD=""
      if [[ -n "$pybin" ]]; then
        # Compute instant local fixes synchronously (<30ms) so dimmed fix ghost appears immediately
        PYTHONPATH="${plugin_dir}${PYTHONPATH:+:$PYTHONPATH}" "$pybin" -m engine.cli record --dir "$cmd_dir" --exit-code "$last_exit" --no-ai --json -- "$cmd_to_save" >/dev/null 2>&1
        _cue_load_dir_cache "$PWD"
        if [[ "${_CUE_PROJ_SRCS[1]}" == "fix" ]]; then
          _CUE_AUTO_SHOW_FIX=1
        fi
        # Also enrich with AI fix suggestions asynchronously when AI is enabled
        if (( _CUE_AI_ENABLED )); then
          local fifo="$_CUE_FIFO"
          (
            PYTHONPATH="${plugin_dir}${PYTHONPATH:+:$PYTHONPATH}" "$pybin" -m engine.cli fix --dir "$cmd_dir" --exit-code "$last_exit" --json "$cmd_to_save" >/dev/null 2>&1
            [[ -p "$fifo" ]] && print -r -- "fix:$cmd_dir" > "$fifo" 2>/dev/null
          ) &!
        fi
      fi
    else
      _CUE_AUTO_SHOW_FIX=0
      _CUE_LAST_ERR_CODE=0
      _CUE_LAST_ERR_CMD=""
      # If a previous command had failed and this command succeeded (e.g. running the fix),
      # suggest the original failed command next!
      if (( last_exit == 0 )) && [[ -n "$_CUE_PENDING_RETRY_CMD" && "$cmd_to_save" != "$_CUE_PENDING_RETRY_CMD" && "$cmd_to_save" != cue* ]]; then
        _CUE_RETRY_CMD="$_CUE_PENDING_RETRY_CMD"
        _CUE_AUTO_SHOW_RETRY=1
      else
        _CUE_AUTO_SHOW_RETRY=0
        _CUE_RETRY_CMD=""
      fi
      _CUE_PENDING_RETRY_CMD=""

      if [[ -n "$pybin" ]]; then
        local fifo="$_CUE_FIFO"
        (
          PYTHONPATH="${plugin_dir}${PYTHONPATH:+:$PYTHONPATH}" "$pybin" -m engine.cli record --dir "$cmd_dir" --exit-code "$last_exit" --no-ai -- "$cmd_to_save" >/dev/null 2>&1
          [[ -p "$fifo" ]] && print -r -- "record:$cmd_dir" > "$fifo" 2>/dev/null
        ) &!
      fi
    fi
  fi
}
