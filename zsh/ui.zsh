# cue Zsh UI helpers, CLI entrypoint, and first-session onboarding check

function _cue_python() {
  if [[ -n "$CUE_PYTHON" ]]; then
    print -r -- "$CUE_PYTHON"
  elif command -v python3 >/dev/null 2>&1; then
    print -r -- "python3"
  else
    print -r -- ""
  fi
}

function _cue_exec() {
  local pybin="$(_cue_python)"
  [[ -z "$pybin" ]] && return 1
  PYTHONPATH="${CUE_PLUGIN_DIR}${PYTHONPATH:+:$PYTHONPATH}" "$pybin" -m engine.cli "$@"
}

function _cue_unhook_current_shell() {
  add-zsh-hook -d chpwd _cue_chpwd_hook 2>/dev/null
  add-zsh-hook -d preexec _cue_preexec_hook 2>/dev/null
  add-zsh-hook -d precmd _cue_precmd_hook 2>/dev/null
  add-zsh-hook -d zshexit _cue_cleanup_notify_pipe 2>/dev/null
  _cue_cleanup_notify_pipe 2>/dev/null
  if zle; then
    _cue_clear_ui
  fi
  zle -A .self-insert self-insert 2>/dev/null || true
  zle -A .backward-delete-char backward-delete-char 2>/dev/null || true
  local restore_tab="${_CUE_ORIG_TAB_WIDGET:-expand-or-complete}"
  [[ "$restore_tab" == "_cue_tab_accept" ]] && restore_tab="expand-or-complete"
  local kmap
  for kmap in main emacs viins; do
    bindkey -M "$kmap" '^I' "$restore_tab" 2>/dev/null || true
  done
  zle -D zle-line-init 2>/dev/null || true
  add-zle-hook-widget -d line-pre-redraw _cue_post_redraw 2>/dev/null || true
  unalias cue 2>/dev/null || true
}

# Public CLI command `cue`
function cue() {
  if [[ "$1" == "jump" || "$1" == "j" ]]; then
    shift
    local jump_target
    jump_target="$(_cue_exec jump --print-path "$@")"
    local jrc=$?
    if (( jrc == 0 )) && [[ -n "$jump_target" && -d "$jump_target" ]]; then
      builtin cd "$jump_target"
    fi
    return $jrc
  fi

  _cue_exec "$@"
  local rc=$?
  # Refresh in-memory cache after commands that mutate context/suggestions/models/token/pins
  case "$1" in
    onboard|token|key|fix|analyze|suggest|ask|prompt|settings|models|context|config|pin|pins|unpin|run|update|upgrade)
      if (( rc == 0 )) && [[ -n "$CUE_PLUGIN_DIR" && -f "$CUE_PLUGIN_DIR/cue.plugin.zsh" && -f "$CUE_PLUGIN_DIR/engine/__init__.py" ]]; then
        if [[ "$1" == "update" || "$1" == "upgrade" || "$1" == "settings" ]]; then
          local disk_ver="" init_raw="$(<"$CUE_PLUGIN_DIR/engine/__init__.py")"
          if [[ "$init_raw" =~ '__version__[[:space:]]*=[[:space:]]*"([^"]+)"' ]]; then
            disk_ver="${match[1]}"
          fi
          if [[ -n "$disk_ver" && "$disk_ver" != "${CUE_VERSION:-}" ]]; then
            CUE_NO_ONBOARD=1 CUE_NO_UPDATE_CHECK=1 source "$CUE_PLUGIN_DIR/cue.plugin.zsh"
            return $rc
          fi
        fi
      fi
      _cue_load_dir_cache "$PWD" 2>/dev/null
      if [[ "$1" == "settings" || "$1" == "token" || "$1" == "key" ]] && (( _CUE_AI_ENABLED )); then
        if (( ${_CUE_PROJ_SRCS[(Ie)ai]} == 0 )); then
          _cue_spawn_analyze "$PWD" 2>/dev/null || true
        fi
      fi
      ;;
    uninstall)
      if (( rc == 0 )); then
        _cue_unhook_current_shell
        unfunction cue 2>/dev/null || true
      fi
      ;;
  esac
  return $rc
}

# Disable Zsh globbing on `cue` args so unquoted natural-language queries like
# `cue ask what is the version of this plugin?` never fail with "no matches found".
alias cue='noglob cue'

function _cue_ver_gt() {
  local a="${1#[vV]}" b="${2#[vV]}"
  local -a pa pb
  pa=(${(s:.:)a%%-*})
  pb=(${(s:.:)b%%-*})
  local -i i va vb
  for (( i=1; i<=3; i++ )); do
    va=${pa[$i]:-0}
    vb=${pb[$i]:-0}
    (( va > vb )) && return 0
    (( va < vb )) && return 1
  done
  return 1
}

# Run cached zero-lag release check on interactive shell open and prompt if a newer version exists
function _cue_maybe_check_update() {
  [[ -o interactive && -t 0 && -t 1 ]] || return 0
  [[ "${CUE_NO_UPDATE_CHECK:-0}" == "1" ]] && return 0

  local cue_home="${CUE_HOME:-$HOME/.cue}"
  local cfg_file="$cue_home/config.json"
  if [[ -f "$cfg_file" ]]; then
    local cfg_raw="$(<"$cfg_file")"
    if [[ "$cfg_raw" =~ '"auto_update_check"[[:space:]]*:[[:space:]]*false' ]]; then
      return 0
    fi
  fi

  local up_file="$cue_home/cache/update_check.json"
  local pybin="$(_cue_python)"
  local latest_ver="" prompted_ver=""
  local -i last_checked=0 prompted_at=0 now=0
  zmodload zsh/datetime 2>/dev/null && now=$EPOCHSECONDS

  if [[ -f "$up_file" ]]; then
    local up_raw="$(<"$up_file")"
    [[ "$up_raw" =~ '"latest_version"[[:space:]]*:[[:space:]]*"([^"]*)"' ]] && latest_ver="${match[1]#[vV]}"
    [[ "$up_raw" =~ '"last_checked_at"[[:space:]]*:[[:space:]]*([0-9]+)' ]] && last_checked="${match[1]}"
    [[ "$up_raw" =~ '"last_prompted_version"[[:space:]]*:[[:space:]]*"([^"]*)"' ]] && prompted_ver="${match[1]#[vV]}"
    [[ "$up_raw" =~ '"last_prompted_at"[[:space:]]*:[[:space:]]*([0-9]+)' ]] && prompted_at="${match[1]}"
  fi

  if [[ -z "$latest_ver" || "$last_checked" -eq 0 ]] || (( now > 0 && (now - last_checked) >= 43200 )); then
    if [[ -n "$pybin" ]]; then
      (
        PYTHONPATH="${CUE_PLUGIN_DIR}${PYTHONPATH:+:$PYTHONPATH}" "$pybin" -m engine.cli update --check --background >/dev/null 2>&1
      ) &!
    fi
  fi

  local cur_ver="${CUE_VERSION:-0.0.0}"
  if [[ -n "$latest_ver" ]] && _cue_ver_gt "$latest_ver" "$cur_ver"; then
    if [[ "$prompted_ver" != "$latest_ver" ]] || (( now > 0 && (now - prompted_at) >= 86400 )); then
      printf '\n\033[33m★\033[0m \033[1mcue:\033[0m Update available (v%s -> \033[32mv%s\033[0m). Do you want to update now (y/N): ' "$cur_ver" "$latest_ver"
      local reply=""
      read -r reply
      _cue_exec update --mark-prompted "$latest_ver" >/dev/null 2>&1 || true
      if [[ "$reply" == [yY] || "$reply" == [yY][eE][sS] ]]; then
        if _cue_exec update --yes --force; then
          CUE_NO_ONBOARD=1 CUE_NO_UPDATE_CHECK=1 source "$CUE_PLUGIN_DIR/cue.plugin.zsh"
        fi
      else
        print -r -- "  Skipped. Run \`cue update\` anytime."
      fi
    fi
  fi
}

# Run interactive onboarding automatically on first interactive session
function _cue_maybe_onboard() {
  [[ -o interactive ]] || return 0
  [[ "${CUE_NO_ONBOARD:-0}" == "1" ]] && return 0

  local cue_home="${CUE_HOME:-$HOME/.cue}"
  local cfg_file="$cue_home/config.json"

  # Auto-migrate legacy ~/.tawh configuration if ~/.cue/config.json doesn't exist yet
  if [[ ! -f "$cfg_file" && -f "$HOME/.tawh/config.json" ]]; then
    _cue_exec status >/dev/null 2>&1 || true
  fi

  if [[ ! -f "$cfg_file" ]]; then
    _cue_exec onboard
    _cue_load_dir_cache "$PWD"
  fi
}
