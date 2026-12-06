#!/usr/bin/env bash
# gitzilla terminal UI helpers. Source me; defines functions and defaults only (no output). macOS bash 3.2.
# One visual language for every tool a person runs by hand (install.sh, bin/rotate, bin/status):
#   [3/11] name · why     a step header                      ui_step
#   ✓ done                something finished                 ui_ok
#   → your turn           the person has to do something     ui_todo, ui_ask_yes, ui_wait_enter
#   ! warning             worth reading, nothing stopped     ui_warn
#   ✗ error               something stopped (stderr)         ui_err
#   details               indented under any of the above    ui_note (dim), ui_text (plain), ui_cmd (a command)
#   ⠋ working … 12s       a wait                             ui_spin_start / ui_spin_stop, ui_run
# Colour only when stdout is a terminal, NO_COLOR is unset and TERM is not "dumb". Animation (the spinner) only when
# stdout is a terminal and TERM is not "dumb". Anywhere else (a pipe, a log file, the tests) the same words are
# printed plain and a spinner is one "… message" line, so output stays readable and stable. GITZILLA_UI=plain forces plain;
# GITZILLA_UI=fancy forces colour and animation (tests).
UI_COLOR=0; UI_ANIM=0; UI_SPIN_PID=""; UI_OUT=""
UI_B=""; UI_D=""; UI_R=""; UI_GREEN=""; UI_YELLOW=""; UI_RED=""; UI_CYAN=""

ui_init() {
  UI_COLOR=0; UI_ANIM=0
  case "${GITZILLA_UI:-}" in
    plain) ;;
    fancy) UI_COLOR=1; UI_ANIM=1 ;;
    *) if [ -t 1 ] && [ "${TERM:-dumb}" != dumb ]; then
         UI_ANIM=1
         [ -n "${NO_COLOR:-}" ] || UI_COLOR=1
       fi ;;
  esac
  if [ "$UI_COLOR" = 1 ]; then
    UI_B=$'\033[1m'; UI_D=$'\033[2m'; UI_R=$'\033[0m'
    UI_GREEN=$'\033[32m'; UI_YELLOW=$'\033[33m'; UI_RED=$'\033[31m'; UI_CYAN=$'\033[36m'
  else
    UI_B=""; UI_D=""; UI_R=""; UI_GREEN=""; UI_YELLOW=""; UI_RED=""; UI_CYAN=""
  fi
}

# ui_step <index> <total> <name> [why]
ui_step() {
  ui_spin_stop
  printf '\n%s[%s/%s] %s%s' "${UI_B}" "$1" "$2" "$3" "${UI_R}"
  [ -z "${4:-}" ] || printf ' %s· %s%s' "${UI_D}" "$4" "${UI_R}"
  printf '\n'
}
ui_title() { ui_spin_stop; printf '\n%s%s%s\n' "${UI_B}" "$*" "${UI_R}"; }
ui_ok()    { ui_spin_stop; printf '  %s✓%s %s\n' "${UI_GREEN}" "${UI_R}" "$*"; }
ui_todo()  { ui_spin_stop; printf '  %s→%s %s\n' "${UI_CYAN}" "${UI_R}" "$*"; }
ui_warn()  { ui_spin_stop; printf '  %s!%s %s\n' "${UI_YELLOW}" "${UI_R}" "$*"; }
ui_err()   { ui_spin_stop; printf '  %s✗%s %s\n' "${UI_RED}" "${UI_R}" "$*" >&2; }
ui_note()  { printf '    %s%s%s\n' "${UI_D}" "$*" "${UI_R}"; }
ui_text()  { printf '    %s\n' "$*"; }
ui_cmd()   { printf '      %s%s%s\n' "${UI_B}" "$*" "${UI_R}"; }

# ui_ask_yes <question> [y|n]: 0 on yes. Enter takes the default (n unless the second argument is y). End of input
# (no terminal, a closed pipe) is always "no": a default never confirms something nobody answered.
ui_ask_yes() {
  local a def="${2:-n}" hint='[y/N]'
  [ "$def" = y ] && hint='[Y/n]'
  ui_spin_stop
  printf '  %s→%s %s %s ' "${UI_CYAN}" "${UI_R}" "$1" "$hint"
  if ! read -r a; then echo; return 1; fi
  case "$a" in
    y|Y|yes|YES|Yes) return 0 ;;
    '') [ "$def" = y ] ;;
    *) return 1 ;;
  esac
}

# ui_wait_enter [prompt]: wait for Enter (returns at once at end of input).
ui_wait_enter() {
  local _x
  ui_spin_stop
  printf '  %s→%s %s ' "${UI_CYAN}" "${UI_R}" "${1:-Press Enter to continue.}"
  read -r _x || echo
  return 0
}

# ui_spin_start <message>: show a spinner with the message and, after 3 s, the seconds waited. Without animation the
# message is printed once ("… message"), so a log still says what was waited for (UI_SPIN_QUIET=1: nothing is
# printed then; for a tool whose results are the whole output, like bin/status). Always pair with ui_spin_stop (every ui_* printer and prompt stops a running spinner first, and
# the caller's EXIT trap should call ui_spin_stop too).
ui_spin_start() {
  ui_spin_stop
  local msg="$1" cols
  if [ "$UI_ANIM" != 1 ]; then [ -n "${UI_SPIN_QUIET:-}" ] || printf '  … %s\n' "$msg"; return 0; fi
  cols="$(tput cols 2>/dev/null)"; case "$cols" in ''|*[!0-9]*) cols=80 ;; esac
  [ "$cols" -ge 30 ] || cols=30
  [ "${#msg}" -le $((cols - 14)) ] || msg="${msg:0:$((cols - 15))}…"
  (
    trap 'exit 0' TERM INT
    frames=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏'); i=0; t0=$SECONDS
    while kill -0 "$$" 2>/dev/null; do # $$ is the script that started the spinner: never outlive it
      s=$((SECONDS - t0)); t=""
      [ "$s" -lt 3 ] || t=" ${UI_D}${s}s${UI_R}"
      printf '\r  %s%s%s %s%s\033[K' "${UI_CYAN}" "${frames[$((i % 10))]}" "${UI_R}" "$msg" "$t"
      i=$((i + 1)); sleep 0.1
    done
  ) &
  UI_SPIN_PID=$!
}
ui_spin_stop() {
  [ -n "$UI_SPIN_PID" ] || return 0
  kill "$UI_SPIN_PID" 2>/dev/null
  wait "$UI_SPIN_PID" 2>/dev/null
  UI_SPIN_PID=""
  printf '\r\033[K'
}

# ui_run <message> <command...>: run a command quietly under a spinner. Its output (stdout and stderr) is kept in
# UI_OUT, in memory only, for the caller to show when it failed. Returns the command's status. stdin is /dev/null.
ui_run() {
  local msg="$1" rc
  shift
  ui_spin_start "$msg"
  UI_OUT="$("$@" 2>&1 </dev/null)"; rc=$?
  ui_spin_stop
  return "$rc"
}

# ui_tail [lines]: the end of UI_OUT, indented, on stderr (after a failed ui_run).
ui_tail() {
  [ -n "$UI_OUT" ] || return 0
  printf '%s\n' "$UI_OUT" | tail -n "${1:-12}" | sed 's/^/    /' >&2
}

ui_init
