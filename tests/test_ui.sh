#!/usr/bin/env bash
# bin/ui.sh tests: the plain form (pipes, logs, tests), prompt defaults, and the spinner's clean-up.
. "$(dirname "$0")/helpers.sh"
UI="$WD_ROOT/bin/ui.sh"
ui() { /bin/bash -c ". '$UI'; $1" 2>&1; }          # stdout is a pipe here: plain
fancy() { GITZILLA_UI=fancy /bin/bash -c ". '$UI'; $1" 2>&1; }

# --- plain output: the same words, no escape codes, no animation
o="$(ui 'ui_step 5 11 hook "sends the signed note"; ui_ok done; ui_todo "your turn"; ui_warn careful; ui_err broke; ui_note detail; ui_text plain; ui_cmd "./x --y"')"
assert_contains "$o" "[5/11] hook · sends the signed note" "step header"
assert_contains "$o" "  ✓ done" "ok line"
assert_contains "$o" "  → your turn" "todo line"
assert_contains "$o" "  ! careful" "warn line"
assert_contains "$o" "  ✗ broke" "error line"
assert_contains "$o" "    detail" "note is indented under its line"
assert_contains "$o" "      ./x --y" "command is indented further"
case "$o" in *$'\033'*|*$'\r'*) _bad "plain output carries no escape codes or carriage returns" ;; *) _ok ;; esac
assert_eq "  ✗ broke" "$(/bin/bash -c ". '$UI'; ui_ok fine; ui_err broke" 2>&1 >/dev/null)" "errors go to stderr, nothing else does"
# NO_COLOR and TERM=dumb never produce colour, even when forced through a terminal-less run
o="$(NO_COLOR=1 ui 'ui_ok x')"; case "$o" in *$'\033'*) _bad "NO_COLOR: no colour" ;; *) _ok ;; esac
# fancy: colour on the symbol, text unchanged
o="$(fancy 'ui_ok done')"
assert_contains "$o" $'\033[32m✓\033[0m done' "fancy: green tick"
o="$(GITZILLA_UI=plain /bin/bash -c ". '$UI'; ui_ok done" 2>&1)"
assert_eq "  ✓ done" "$o" "GITZILLA_UI=plain forces plain"
# a colour variable next to a non-ASCII symbol must keep every byte of the symbol (bash 3.2 reads the byte into the name)
o="$(fancy 'printf "%s\n" "  ${UI_CYAN}→${UI_R} prompt"')"
assert_contains "$o" $'\033[36m→\033[0m prompt' "the arrow survives next to a colour variable"

# --- ui_ask_yes: Enter takes the default, end of input is always no
ask() { printf "$1" | /bin/bash -c ". '$UI'; ui_ask_yes 'Go?' $2; echo rc=\$?" 2>&1; }
assert_contains "$(ask 'y\n' '')" "rc=0" "y is yes"
assert_contains "$(ask 'YES\n' '')" "rc=0" "YES is yes"
assert_contains "$(ask 'n\n' y)" "rc=1" "n is no, whatever the default"
assert_contains "$(ask 'maybe\n' y)" "rc=1" "anything else is no"
assert_contains "$(ask '\n' '')" "rc=1" "Enter: default no"
assert_contains "$(ask '\n' y)" "rc=0" "Enter: default yes when asked for"
assert_contains "$(ask '\n' '')" "[y/N]" "hint shows the default no"
assert_contains "$(ask '\n' y)" "[Y/n]" "hint shows the default yes"
assert_contains "$(/bin/bash -c ". '$UI'; ui_ask_yes 'Go?' y; echo rc=\$?" 2>&1 </dev/null)" "rc=1" "end of input is no even with default yes"
assert_contains "$(/bin/bash -c ". '$UI'; ui_wait_enter 'Press Enter.'; echo after" 2>&1 </dev/null)" "after" "ui_wait_enter returns at end of input"

# --- ui_run: status and output of the command; quiet on success
o="$(ui 'ui_run "working" sh -c "echo out; echo err >&2; exit 3"; echo "rc=$? [$UI_OUT]"')"
assert_contains "$o" "rc=3" "ui_run returns the command's status"
assert_contains "$o" "[out" "ui_run keeps stdout"
assert_contains "$o" "err]" "ui_run keeps stderr"
assert_contains "$o" "  … working" "plain: a wait is one line saying what is waited for"
o="$(ui 'ui_run "working" sh -c "echo noisy"; echo "rc=$?"')"
case "$o" in *noisy*) _bad "ui_run must not print the command's output itself" ;; *) _ok ;; esac
assert_contains "$(ui 'ui_run w sh -c "echo a; echo b; exit 1"; ui_tail 1' )" "    b" "ui_tail shows the end of the output, indented"

# --- spinner: draws on one line, is cleared, never outlives the script
o="$(fancy 'ui_spin_start "deploying"; sleep 0.35; ui_ok deployed')"
assert_contains "$o" "deploying" "spinner shows its message"
assert_contains "$o" $'\r\033[K' "spinner line is cleared before the next line"
assert_contains "$o" "deployed" "the result follows"
# a long message is cut to the terminal width (a wrapped spinner line cannot be redrawn)
o="$(COLUMNS=40 fancy 'ui_spin_start "$(printf "x%.0s" $(seq 1 300))"; sleep 0.25; ui_spin_stop')"
[ "$(printf '%s' "$o" | tr '\r' '\n' | awk '{ if (length($0) > m) m = length($0) } END { print (m < 200) ? "ok" : "long" }')" = ok ] && _ok || _bad "spinner message is cut to the width"
# the script exits with a spinner still running: the spinner stops by itself
GITZILLA_UI=fancy /bin/bash -c ". '$UI'; ui_spin_start orphan; echo \$UI_SPIN_PID > '$T/spin.pid'; exit 0" >/dev/null 2>&1
sp="$(cat "$T/spin.pid")"; i=0
while kill -0 "$sp" 2>/dev/null && [ "$i" -lt 30 ]; do sleep 0.1; i=$((i + 1)); done
kill -0 "$sp" 2>/dev/null && { _bad "an orphaned spinner must stop by itself"; kill "$sp" 2>/dev/null; } || _ok
# stopping twice, or with nothing running, is harmless
assert_eq "" "$(ui 'ui_spin_stop; ui_spin_stop')" "ui_spin_stop with no spinner prints nothing"

finish
