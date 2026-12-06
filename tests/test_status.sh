#!/usr/bin/env bash
# bin/status, bin/gitzilla and wd_rotate_days. Every external command is a stub: nothing here reaches the network,
# the real gh login, launchd or the real ~/.config.
. "$(dirname "$0")/helpers.sh"
STATE="$GITZILLA_STATE_DIR"
NOW=1760000000
DAY=86400
STATUS="$WD_ROOT/bin/status"
export GITZILLA_NOW=$NOW GITZILLA_UI=plain
export GITZILLA_CURL="$T/curl.sh" GITZILLA_GH_CMD="$T/gh.sh" GITZILLA_LAUNCHCTL_CMD="$T/launchctl.sh"
make_test_key

cat > "$T/curl.sh" <<STUB
#!/bin/sh
out=""; url=""; auth=0
while [ \$# -gt 0 ]; do case "\$1" in -o) out="\$2"; shift ;; --max-time|-w) shift ;; -H) case "\$2" in X-Gitzilla-Auth:*) auth=1 ;; esac; shift ;; -*) ;; *) url="\$1" ;; esac; shift; done
echo "\$url auth=\$auth" >> "$T/curl.log"
case "\$url" in
  https://o.example/health) code="\$(cat "$T/org.code" 2>/dev/null || echo 200)"; body='{"ok":true,"mode":"org","org":"acme"}' ;;
  */health) code="\$(cat "$T/health.code" 2>/dev/null || echo 200)"; body='{"ok":true}' ;;
  */queue\?after=*) code="\$(cat "$T/queue.code" 2>/dev/null || echo 200)"; body="\$(cat "$T/queue.body" 2>/dev/null || echo '{"events":[],"next":0}')" ;;
  *) code=404; body="" ;;
esac
[ "\$out" = /dev/null ] || [ -z "\$out" ] || printf '%s' "\$body" > "\$out"
printf '%s' "\$code"
STUB
cat > "$T/gh.sh" <<STUB
#!/bin/sh
echo "\$*" >> "$T/gh.log"
[ -f "$T/gh.fail" ] && exit 1
printf 'HTTP/2.0 200 OK\r\n'
[ -f "$T/gh.expiry" ] && printf 'Github-Authentication-Token-Expiration: %s\r\n' "\$(cat "$T/gh.expiry")"
printf '\r\n{"login":"Alice"}\n'
STUB
cat > "$T/launchctl.sh" <<STUB
#!/bin/sh
echo "\$*" >> "$T/lc.log"
job="\${2##*.}"
grep -qx "\$job" "$T/lc.missing" 2>/dev/null && exit 113
printf '\tstate = not running\n\truns = 12\n\tlast exit code = %s\n' "\$(cat "$T/lc.code.\$job" 2>/dev/null || echo 0)"
STUB
chmod +x "$T"/*.sh

day() { date -u -r "$1" '+%Y-%m-%d' 2>/dev/null || date -u -d "@$1" '+%Y-%m-%d'; }
stamp() { date -u -r "$1" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date -u -d "@$1" '+%Y-%m-%d %H:%M:%S'; }
setup() { # a healthy personal install
  rm -rf "${STATE:?}" "${GITZILLA_CONFIG_DIR:?}" "${T:?}/hooks"
  rm -f "${T:?}"/*.log "${T:?}"/*.code "${T:?}"/lc.* "${T:?}/gh.fail" "${T:?}/gh.expiry" "${T:?}/queue.body"
  mkdir -p "$STATE/mirrors/alice__app.git" "$STATE/mirrors/alice__site.git" "$STATE/log" "$GITZILLA_CONFIG_DIR" "$T/hooks"
  printf 'OWNER=Alice\nGITZILLA_URL=https://w.example\nGITZILLA_HOME=%q\nNOTE_PUBKEY_FILE=%q\n' "$WD_ROOT" "$T/key.pub" > "$GITZILLA_CONFIG_DIR/config"
  echo self-test > "$STATE/install-step"
  printf 'alice/app private\nalice/site public\n' > "$STATE/repos.txt"
  echo 7 > "$STATE/queue-cursor"
  jq -cn --argjson n "$NOW" '{gh:{last:($n-2*86400),step:null,snooze_until:0},ssh:{last:($n-6*86400),step:null,snooze_until:0}}' > "$STATE/rotation.json"
  printf '#!/bin/sh\ninput="$(cat)"\n# gitzilla: push note (fail-open)\nprintf '"'"'%%s\\n'"'"' "$input" | "%s/bin/note" "$@" || true\n' "$WD_ROOT" > "$T/hooks/pre-push"
  chmod +x "$T/hooks/pre-push"
  git config --global core.hooksPath "$T/hooks"
  echo "$(stamp $((NOW + 5 * DAY + 3600))) UTC" > "$T/gh.expiry"
}
run() { bash "$STATUS" "$@" >"$T/out" 2>"$T/err" </dev/null; echo $? > "$T/rc"; }
rc() { cat "$T/rc"; }
out() { cat "$T/out"; }
has() { assert_contains "$(out)" "$1" "$2"; }
hasnt() { case "$(out)" in *"$1"*) _bad "$2 (found '$1')" ;; *) _ok ;; esac; }
sums() { find "$STATE" "$GITZILLA_CONFIG_DIR" -type f -exec cksum {} + | sort; }

# --- 1. healthy
setup
before="$(sums)"
run
assert_eq 0 "$(rc)" "healthy: exit 0 ($(out | tail -3))"
assert_eq "" "$(cat "$T/err")" "healthy: nothing on stderr"
has "gitzilla status · Alice" "healthy: title names the account"
has "✓ install complete" "healthy: install row"
has "✓ Worker reachable: https://w.example" "healthy: Worker row"
has "✓ Worker accepts this Mac's push-note key" "healthy: queue row"
has "✓ push hook installed: $T/hooks/pre-push" "healthy: hook row"
has "✓ background jobs loaded and healthy: agent, reconcile, rotate" "healthy: jobs row"
has "✓ 2 repositories watched, each with a local copy" "healthy: repos row"
has "✓ gh token valid, expires in 5 days ($(day $((NOW + 5 * DAY + 3600))))" "healthy: token expiry"
has "✓ gh token rotation: last one 2 days ago, next in 3 days" "healthy: gh rotation"
has "✓ SSH key rotation: last one 6 days ago, next in 84 days" "healthy: ssh rotation uses the 90-day default"
has "✓ Everything is working." "healthy: summary"
hasnt "…" "healthy: no waiting lines when piped"
hasnt "✗" "healthy: no error mark"
assert_eq "$before" "$(sums)" "healthy: status changes no file"
assert_contains "$(cat "$T/curl.log")" "https://w.example/queue?after=7 auth=1" "healthy: queue read is signed and starts at the cursor"
assert_contains "$(cat "$T/gh.log")" "api -i user" "healthy: one gh request"
case "$(cat "$T/gh.log")" in *auth*) _bad "status must not call gh auth" ;; *) _ok ;; esac
echo '{"events":[{"seq":8},{"seq":9}],"next":9}' > "$T/queue.body"; run
has "(2 events waiting for the next agent run)" "healthy: says how many events wait"

# --- 2. not installed
setup; rm -f "$GITZILLA_CONFIG_DIR/config"; run
assert_eq 1 "$(rc)" "no config: exit 1"
has "gitzilla is not installed here" "no config: says so"
has "$WD_ROOT/install.sh" "no config: the install command"
assert_eq no "$([ -e "$T/curl.log" ] && echo yes || echo no)" "no config: no network call"

# --- 3. install not finished: a warning, not a failure
setup; echo mirrors > "$STATE/install-step"; run
assert_eq 0 "$(rc)" "unfinished install: exit 0"
has "! the install is not finished (last completed step: mirrors)" "unfinished install: names the step"
has "gitzilla is working, with 1 thing to look at." "unfinished install: summary counts the warning"
setup; printf 'GITZILLA_HOME=%q\n' "$T/gone" >> "$GITZILLA_CONFIG_DIR/config"; run
assert_eq 1 "$(rc)" "install folder gone: exit 1"
has "✗ the install folder is gone: $T/gone" "install folder gone: says so"
has "$WD_ROOT/install.sh --relink" "install folder gone: the relink command"

# --- 4. Worker
setup; echo 500 > "$T/health.code"; run
assert_eq 1 "$(rc)" "worker down: exit 1"
has "✗ the Worker does not answer: https://w.example (HTTP 500)" "worker down: says so"
has "$WD_ROOT/install.sh --from-step worker" "worker down: the redeploy command"
hasnt "push-note key" "worker down: the queue is not tried"
setup; echo 401 > "$T/queue.code"; run
assert_eq 1 "$(rc)" "queue 401: exit 1"
has "✗ the Worker refused this Mac's push-note key (HTTP 401)" "queue 401: says so"
has "clock is off by more than 5 minutes" "queue 401: names the usual causes"
setup; GITZILLA_SIGN_KEY="$T/nokey" run
assert_eq 1 "$(rc)" "cannot sign: exit 1"
has "✗ this Mac cannot sign with the push-note key" "cannot sign: says so"
setup; echo $((NOW - 7200)) > "$STATE/queue-fail-since"; run
assert_eq 0 "$(rc)" "agent queue trouble: exit 0"
has "! the background agent has had trouble reading the queue since" "agent queue trouble: warns"

# --- 5. hook
setup; git config --global --unset core.hooksPath; run
assert_eq 1 "$(rc)" "no hooksPath: exit 1"
has "✗ the push hook is not installed" "no hooksPath: says so"
has "$WD_ROOT/install.sh --from-step hook" "no hooksPath: the fix"
setup; printf '#!/bin/sh\nexit 0\n' > "$T/hooks/pre-push"; run
has "✗ the push hook is not installed" "hook without the note: says so"
setup; chmod -x "$T/hooks/pre-push"; run
has "✗ the push hook is not executable" "hook not executable: says so"
setup; sed -i.bak "s|$WD_ROOT/bin/note|/old/place/bin/note|" "$T/hooks/pre-push"; run
assert_eq 1 "$(rc)" "hook elsewhere: exit 1"
has "✗ the push hook points at another folder" "hook elsewhere: says so"

# --- 6. background jobs
setup; echo rotate > "$T/lc.missing"; run
assert_eq 1 "$(rc)" "job missing: exit 1"
has "✗ background jobs not loaded: rotate" "job missing: names it"
has "$WD_ROOT/install.sh --from-step launchd" "job missing: the fix"
setup; echo 126 > "$T/lc.code.agent"; echo "/bin/bash: $WD_ROOT/bin/agent: Operation not permitted" > "$STATE/log/agent.out"; run
assert_eq 1 "$(rc)" "job failing (protected folder): exit 1"
has "✗ background jobs failing: agent (exit 126)" "job failing: names it and the exit status"
has "macOS does not let background jobs read this folder" "job failing (protected folder): explains"
has "./install.sh --from-step hook" "job failing (protected folder): the move-and-reinstall command"
setup; echo 1 > "$T/lc.code.reconcile"; run
has "✗ background jobs failing: reconcile (exit 1)" "job failing: other reason"
has "tail -n 20 $STATE/log/*.out" "job failing: where to look"

# --- 7. repos
setup; rmdir "$STATE/mirrors/alice__site.git"; run
assert_eq 0 "$(rc)" "mirror missing: exit 0"
has "! 2 repositories watched, 1 without a local copy" "mirror missing: warns"
has "$WD_ROOT/install.sh --from-step mirrors" "mirror missing: the fix"
setup; : > "$STATE/repos.txt"; run
has "! no repositories on the watch list" "empty watch list: warns"
setup; echo 'alice/app private' > "$STATE/repos.txt"; run
has "✓ 1 repository watched, each with a local copy" "one repo: singular"

# --- 8. gh token
setup; : > "$T/gh.fail"; run
assert_eq 1 "$(rc)" "gh fails: exit 1"
has "✗ gh cannot reach GitHub with its token" "gh fails: says so"
has "$WD_ROOT/bin/rotate gh" "gh fails: the fix"
setup; rm -f "$T/gh.expiry"; run
assert_eq 0 "$(rc)" "no expiry: exit 0"
has "! the gh token has no expiry date" "no expiry: warns"
setup; echo "$(day $((NOW - 2 * DAY))) 00:00:00 UTC" > "$T/gh.expiry"; run
assert_eq 1 "$(rc)" "expired: exit 1"
has "✗ the gh token expired on $(day $((NOW - 2 * DAY)))" "expired: says when"
setup; echo "$(stamp $((NOW + 3600))) UTC" > "$T/gh.expiry"; run
has "! the gh token expires within a day" "expires soon: warns"
setup; echo "$(stamp $((NOW + 3 * DAY + 60))) +0000" > "$T/gh.expiry"; run
has "✓ gh token valid, expires in 3 days" "expiry with a numeric zone"

# --- 9. rotation
setup; jq -c --argjson n "$NOW" '.gh.last = ($n - 6*86400)' "$STATE/rotation.json" > "$T/rj" && cp "$T/rj" "$STATE/rotation.json"; run
assert_eq 0 "$(rc)" "gh due: exit 0"
has "! gh token rotation: due (last one 6 days ago; gitzilla asks every 5 days)" "gh due: warns"
has "$WD_ROOT/bin/rotate gh" "gh due: the command"
setup; echo 'ROTATE_SSH_DAYS=5' >> "$GITZILLA_CONFIG_DIR/config"; run
has "! SSH key rotation: due (last one 6 days ago; gitzilla asks every 5 days)" "ssh interval from the config"
setup; echo 'ROTATE_GH_DAYS=10' >> "$GITZILLA_CONFIG_DIR/config"; run
has "✓ gh token rotation: last one 2 days ago, next in 8 days" "gh interval from the config"
setup; jq -c '.ssh.step = "add"' "$STATE/rotation.json" > "$T/rj" && cp "$T/rj" "$STATE/rotation.json"; run
has "! SSH key rotation: started but not finished (last completed step: add)" "unfinished rotation: warns"
has "$WD_ROOT/bin/rotate ssh" "unfinished rotation: the command"
setup; jq -c '.ssh.start = "install"' "$STATE/rotation.json" > "$T/rj" && cp "$T/rj" "$STATE/rotation.json"; run
has "✓ SSH key rotation: counted from the install, 6 days ago, next in 84 days" "clock started by the installer: says so"
setup; rm -f "$STATE/rotation.json"; run
has "! gh token rotation: not done on this Mac yet" "never rotated: gh"
has "! SSH key rotation: not done on this Mac yet" "never rotated: ssh"
has "with 2 things to look at" "never rotated: summary plural"

# --- 10. joined orgs
setup; echo 'ORG_WORKERS=acme=https://o.example' >> "$GITZILLA_CONFIG_DIR/config"; run
assert_eq 0 "$(rc)" "org joined: exit 0"
has "✓ joined org acme: its Worker is reachable" "org joined: row"
echo 503 > "$T/org.code"; run
assert_eq 1 "$(rc)" "org Worker down: exit 1"
has "✗ joined org acme: its Worker does not answer (https://o.example, HTTP 503)" "org Worker down: says so"
has "1 problem." "org Worker down: summary"

# --- 11. a profile: no hook, no rotation, two jobs with the profile's labels
setup
PC="$T/pconfig"; PS="$T/pstate"; mkdir -p "$PC" "$PS/mirrors/acme__app.git"
printf 'OWNER=acme\nMODE=org\nORG=acme\nGITZILLA_URL=https://w.example\nGITZILLA_HOME=%q\nNOTE_PUBKEY_FILE=%q\n' "$WD_ROOT" "$T/key.pub" > "$PC/config"
echo self-test > "$PS/install-step"; echo 'acme/app private' > "$PS/repos.txt"
prun() { GITZILLA_PROFILE=org-acme GITZILLA_CONFIG_DIR="$PC" GITZILLA_STATE_DIR="$PS" run; }
prun
assert_eq 0 "$(rc)" "profile: exit 0 ($(out | tail -2))"
has "gitzilla status · acme (profile org-acme)" "profile: title"
has "✓ background jobs loaded and healthy: agent, reconcile" "profile: two jobs"
hasnt "rotat" "profile: no rotation rows"
hasnt "push hook" "profile: no hook row"
assert_contains "$(cat "$T/lc.log")" "io.github.gitzilla.org-acme.agent" "profile: its own launchd label"
: > "$T/gh.fail"; prun
has "GITZILLA_PROFILE=org-acme GITZILLA_INSTALL_STOP_AFTER=prereqs $WD_ROOT/install.sh --from-step prereqs" "profile, gh fails: the profile's token command"
echo mirrors > "$PS/install-step"; rm -f "$T/gh.fail"; prun
has "$WD_ROOT/install.sh --org acme" "org profile: the installer command names the org"

# --- 12. arguments, colour
setup; run bogus
assert_eq 2 "$(rc)" "unknown argument: exit 2"
run --help
assert_eq 0 "$(rc)" "--help: exit 0"
has "is gitzilla working on this Mac" "--help: says what it is"
GITZILLA_UI=fancy run
assert_eq 0 "$(rc)" "fancy: exit 0"
has $'\033[32m✓\033[0m install complete' "fancy: coloured marks"

# --- 13. the gitzilla front door
GZ="$WD_ROOT/bin/gitzilla"
setup
bash "$GZ" status >"$T/out" 2>&1 </dev/null; assert_eq 0 "$?" "gitzilla status: exit 0"
has "✓ Everything is working." "gitzilla status: runs bin/status"
ln -s "$GZ" "$T/gitzilla-link"; bash "$T/gitzilla-link" status >"$T/out" 2>&1 </dev/null
assert_eq 0 "$?" "gitzilla through a symlink: exit 0"
bash "$GZ" >"$T/out" 2>&1 </dev/null; assert_eq 2 "$?" "gitzilla alone: exit 2"
has "usage: gitzilla <command>" "gitzilla alone: usage"
bash "$GZ" nope >"$T/out" 2>&1 </dev/null; assert_eq 2 "$?" "gitzilla nope: exit 2"
has "unknown command: nope" "gitzilla nope: says so"
bash "$GZ" help >"$T/out" 2>&1 </dev/null; assert_eq 0 "$?" "gitzilla help: exit 0"
bash "$GZ" rotate interval >"$T/out" 2>&1 </dev/null; assert_eq 0 "$?" "gitzilla rotate interval: exit 0"
has "gh token : asked every 5 days" "gitzilla rotate interval: gh default"
has "SSH key  : asked every 90 days" "gitzilla rotate interval: ssh default"
bash "$GZ" rotate bogus >"$T/out" 2>&1 </dev/null; assert_eq 2 "$?" "gitzilla rotate bogus: the exit status of bin/rotate"

# version, relink, and gitzilla-style commands when gitzilla is on PATH
bash "$GZ" version >"$T/out" 2>&1 </dev/null; assert_eq 0 "$?" "gitzilla version: exit 0"
assert_eq "gitzilla $(head -n1 "$WD_ROOT/VERSION")" "$(out)" "gitzilla version: prints VERSION"
case "$(head -n1 "$WD_ROOT/VERSION")" in [0-9]*.[0-9]*.[0-9]*) _ok ;; *) _bad "VERSION is not x.y.z" ;; esac
bash "$GZ" --version >"$T/out" 2>&1 </dev/null; has "gitzilla $(head -n1 "$WD_ROOT/VERSION")" "gitzilla --version"
setup; jq -c --argjson n "$NOW" '.gh.last = ($n - 6*86400)' "$STATE/rotation.json" > "$T/rj" && cp "$T/rj" "$STATE/rotation.json"
echo mirrors > "$STATE/install-step"
bash "$GZ" status >"$T/out" 2>&1 </dev/null
has "$WD_ROOT/bin/rotate gh" "started by path: commands are paths"
mkdir -p "$T/pathbin"; ln -s "$GZ" "$T/pathbin/gitzilla"
PATH="$T/pathbin:$PATH" gitzilla status >"$T/out" 2>&1 </dev/null
has "gitzilla rotate gh" "gitzilla on PATH: the rotate command is a gitzilla command"
has "gitzilla install" "gitzilla on PATH: the install command is a gitzilla command"
hasnt "$WD_ROOT/bin/rotate" "gitzilla on PATH: no script paths"
PATH="$T/pathbin:$PATH" gitzilla rotate interval >"$T/out" 2>&1 </dev/null
has "(change: gitzilla rotate interval gh <1-30>)" "gitzilla on PATH: the interval hint"
setup; printf 'GITZILLA_HOME=%q\n' "$T/elsewhere" >> "$GITZILLA_CONFIG_DIR/config"; mkdir -p "$T/elsewhere/bin"; run
has "! this copy ($WD_ROOT) is not the installed one ($T/elsewhere)" "another copy installed: warns"
has "$WD_ROOT/install.sh --relink" "another copy installed: the relink command"
bash "$GZ" relink --from-step hook >"$T/out" 2>&1 </dev/null; assert_eq 2 "$?" "gitzilla relink: hands over to install.sh --relink"

# --- 14. wd_rotate_days
days() { ( . "$WD_ROOT/bin/lib.sh"; ROTATE_GH_DAYS="$1"; ROTATE_SSH_DAYS="$1"; echo "$(wd_rotate_days gh) $(wd_rotate_days ssh)" ); }
assert_eq "5 90" "$(days '')" "interval: defaults"
assert_eq "7 7" "$(days 7)" "interval: a valid value"
assert_eq "30 30" "$(days 30)" "interval: gh upper bound"
assert_eq "5 31" "$(days 31)" "interval: 31 is too long for gh"
assert_eq "5 365" "$(days 365)" "interval: ssh upper bound"
assert_eq "5 90" "$(days 366)" "interval: too long for both"
assert_eq "5 90" "$(days 0)" "interval: zero falls back"
assert_eq "5 90" "$(days abc)" "interval: not a number falls back"
assert_eq "5 90" "$(days '7; echo x')" "interval: junk falls back"
assert_eq "8 8" "$(days 008)" "interval: leading zeros are decimal"
assert_eq "5 90" "$(days 99999999999999999999)" "interval: a huge number falls back"

finish
