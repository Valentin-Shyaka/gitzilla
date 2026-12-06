#!/usr/bin/env bash
# install.sh [--from-step <name>] — guided, resumable install of the gitzilla. Compatible with macOS bash 3.2.
# install.sh --join-org <worker-url> — join an organization's gitzilla (personal profile; see join_org below).
# install.sh --org <org-login> [--from-step <name>] — an org admin installs the organization's gitzilla (see below).
#
# GITZILLA_PROFILE=<name> installs a separate instance (bin/lib.sh: its own config, state and launchd labels
# io.github.gitzilla.<name>.<job>); unset = personal. In a plain profile the worker step refuses (it would deploy over
# the personal Worker; profile Workers come with --org), the hook and first-rotation steps are skipped (both belong to
# the personal profile), and launchd loads only the agent and reconcile jobs (no rotate job).
#
# --org <org-login>: the profile org-<login> (lower-cased) in org mode. Its steps are
#   prereqs note-key worker github-app repos mirrors launchd self-test
# (no hook, known-keys or first-rotation). In any profile the prereqs step sets up the profile's own gh login
# (profile_gh_login: a read-only fine-grained token owned by the org, in GH_CONFIG_DIR=<profile config>/gh); the
# github-app step has the admin create a missing drill repo on GitHub (that token cannot). The worker step deploys the Worker named gitzilla-<login> (every wrangler
# deploy and secret call carries --name gitzilla-<login>, never touching the personal Worker "gitzilla") with
# --var MODE:org --var ORG:<login> --var ADMIN_PUBKEYS:<the push-note key> and writes OWNER=<login>, MODE=org,
# ORG=<login>, WORKER_NAME and WEB_FLOW into the profile's config. GITZILLA_WEB_FLOW=orange|silent (default: the
# config's WEB_FLOW, else orange) is deployed as the Worker var WEB_FLOW. A rerun may name the profile instead
# (GITZILLA_PROFILE=org-<login> ./install.sh ...): a profile whose config says MODE=org is in org mode too.
#
# Steps (in order): prereqs note-key worker github-app hook repos mirrors known-keys launchd first-rotation self-test
# $STATE/install-step holds the last completed step; a rerun resumes after it. --from-step <name> forces the start.
#
# No secret is ever written to disk or to the log: WEBHOOK_SECRET and NTFY_TOPIC are printed once and piped to
# `wrangler secret put` on stdin; the (optional) Slack URL, red-alert call numbers and ntfy call token are read
# silently and piped the same way.
#
# Env overrides (tests): GITZILLA_GH_CMD, GITZILLA_NPM_CMD, GITZILLA_NPX_CMD, GITZILLA_OPEN_CMD, GITZILLA_PBPASTE_CMD,
# GITZILLA_CURL, GITZILLA_LAUNCHCTL_CMD, GITZILLA_NOTIFY_TEST_CMD, GITZILLA_RM_CMD, GITZILLA_LAUNCHD_POLL/RETRY, GITZILLA_RECONCILE_CMD, GITZILLA_ROTATE_CMD, GITZILLA_SECRETIVE_APP,
# GITZILLA_REMOTE_URL_TEMPLATE, GITZILLA_POLL_INTERVAL, GITZILLA_POLL_TIMEOUT, GITZILLA_INSTALL_STOP_AFTER (stop
# after that step).
# Output (bin/ui.sh): colour and spinners in a terminal, the same words plain anywhere else. NO_COLOR=1 turns colour
# off, GITZILLA_UI=plain turns colour and animation off, GITZILLA_UI=fancy forces both (tests).
# GITZILLA_DRILL_PUSH=manual: the person makes the test pushes of the github-app and self-test steps (default auto: the
# installer pushes to the drill repo itself). GITZILLA_ALLOW_PROTECTED_DIR=1 skips the refusal of a clone under
# ~/Documents, ~/Desktop, ~/Downloads or a cloud folder (protected_dir_check).
# Install-time setting: GITZILLA_DRILL_REPO (name of the throwaway drill repo; default gitzilla-drill), saved in the
# config as DRILL_REPO by the worker step. GITZILLA_ALERT_TZ (IANA zone for the local time in alerts; default: the
# config's ALERT_TZ, else the Mac's zone from /etc/localtime), deployed as the Worker var ALERT_TZ and saved in the
# config. GITZILLA_LOCALTIME (tests) replaces /etc/localtime; GITZILLA_NODE_PATH_FILE (tests) replaces
# ~/.config/gitzilla/node-path.
#
# install.sh --relink: point the push hook, the LaunchAgents and the config at the folder this script runs from, and
# nothing else (no step is rerun, the install progress is untouched). For an install folder that was moved, or replaced
# by a package (a clone that becomes a Homebrew install).
#
# Nothing is written into the install folder: a package manager owns it and replaces it on upgrade. The Worker is built
# in place only in a clone; from a package (a Homebrew keg, or any folder this user cannot write) worker/ is copied to
# $STATE/worker-build and built there. GITZILLA_WORKER_BUILD=copy|inplace forces one (tests).
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
USAGE="usage: install.sh [--from-step <name>]
       install.sh --org <org-login> [--from-step <name>]
       install.sh --join-org <https-worker-url>
       install.sh --relink"
# --org picks the profile, so it is read before bin/lib.sh chooses the config and state directories.
ORG_LOGIN=""; org_set=0
_args=("$@"); _i=0
while [ "$_i" -lt "${#_args[@]}" ]; do
  case "${_args[$_i]}" in
    --from-step|--join-org) _i=$((_i + 1)) ;;
    --org) org_set=1; ORG_LOGIN="${_args[$((_i + 1))]:-}"; _i=$((_i + 1)) ;;
  esac
  _i=$((_i + 1))
done
unset _args _i
if [ "$org_set" = 1 ]; then
  ORG_LOGIN="$(printf '%s' "$ORG_LOGIN" | tr '[:upper:]' '[:lower:]')"
  # an organization login: letters, digits, hyphens (GitHub allows no "_" in org names, unlike WD_LOGIN_RE for users),
  # and it must fit the profile name org-<login>
  _re='^[a-z0-9][a-z0-9-]{0,38}$'
  [[ $ORG_LOGIN =~ $_re ]] || { printf 'install: --org needs the organization'"'"'s GitHub login (1-39 letters, digits or hyphens, not starting with a hyphen)\n%s\n' "$USAGE" >&2; exit 2; }
  unset _re
  # the profile name org-<login> must be a valid profile name (at most 40 characters), the Worker name at most 63
  [ "${#ORG_LOGIN}" -le 36 ] || { echo "install: the org login '$ORG_LOGIN' is too long: the profile name org-$ORG_LOGIN may have at most 40 characters" >&2; exit 2; }
  _w="gitzilla-$ORG_LOGIN"
  [ "${#_w}" -le 63 ] || { echo "install: the Worker name $_w is longer than 63 characters" >&2; exit 2; }
  unset _w
  if [ -n "${GITZILLA_PROFILE:-}" ] && [ "$GITZILLA_PROFILE" != "org-$ORG_LOGIN" ]; then
    echo "install: --org $ORG_LOGIN installs the profile org-$ORG_LOGIN, but GITZILLA_PROFILE is '$GITZILLA_PROFILE'; drop GITZILLA_PROFILE" >&2; exit 2
  fi
  GITZILLA_PROFILE="org-$ORG_LOGIN"; export GITZILLA_PROFILE # the steps' child commands (reconcile seed, notify-test) too
  # the org profile lives in ~/.config/gitzilla/org-<login> and ~/.local/state/gitzilla/org-<login>, always: exported
  # directories (copied from a launchd job, or the personal ones) would make it read and rewrite another instance
  if [ -n "${GITZILLA_CONFIG_DIR:-}" ] || [ -n "${GITZILLA_STATE_DIR:-}" ]; then
    echo "install: --org ignores the exported GITZILLA_CONFIG_DIR / GITZILLA_STATE_DIR (the org profile uses ~/.config/gitzilla/org-$ORG_LOGIN and ~/.local/state/gitzilla/org-$ORG_LOGIN)"
    unset GITZILLA_CONFIG_DIR GITZILLA_STATE_DIR
  fi
fi
. "$here/bin/lib.sh"
. "$here/bin/ui.sh"
GITZILLA_HOME="$here"
GH="${GITZILLA_GH_CMD:-gh}"
NPM="${GITZILLA_NPM_CMD:-npm}"
NPX="${GITZILLA_NPX_CMD:-npx}"
OPEN="${GITZILLA_OPEN_CMD:-open}"
PBPASTE="${GITZILLA_PBPASTE_CMD:-pbpaste}"
CURL="${GITZILLA_CURL:-curl}"
LAUNCHCTL="${GITZILLA_LAUNCHCTL_CMD:-launchctl}"
RM="${GITZILLA_RM_CMD:-rm}"
LPOLL="${GITZILLA_LAUNCHD_POLL:-0.25}"
LRETRY="${GITZILLA_LAUNCHD_RETRY:-1}"
RECONCILE="${GITZILLA_RECONCILE_CMD:-$GITZILLA_HOME/bin/reconcile}"
ROTATE="${GITZILLA_ROTATE_CMD:-$GITZILLA_HOME/bin/rotate}"
NOTIFY_TEST="${GITZILLA_NOTIFY_TEST_CMD:-$GITZILLA_HOME/bin/notify-test}"
SECRETIVE_APP="${GITZILLA_SECRETIVE_APP:-/Applications/Secretive.app}"
REMOTE_TPL="${GITZILLA_REMOTE_URL_TEMPLATE:-git@github.com:%s.git}"
POLL_INTERVAL="${GITZILLA_POLL_INTERVAL:-5}"
POLL_TIMEOUT="${GITZILLA_POLL_TIMEOUT:-180}"
KEY_RE='^(ssh-|ecdsa-|sk-)[^ ]+ [A-Za-z0-9+/=]+'
LABEL_PREFIX="io.github.gitzilla${GITZILLA_PROFILE:+.$GITZILLA_PROFILE}" # personal: io.github.gitzilla.<job>
STEPS="prereqs note-key worker github-app hook repos mirrors known-keys launchd first-rotation self-test"
STEPFILE="$STATE/install-step"
PUBFILE="$GITZILLA_CONFIG_DIR/push-note.pub"
HOOK="" # set by step_hook from core.hooksPath
HOOK_MARK="# gitzilla: push note (fail-open)"
HOOK_ANCHOR='done <<< "$input"'
HOOK_STANDALONE="# gitzilla standalone pre-push hook"
HOOK_PREV_NAME="pre-push.gitzilla-prev"
HOOK_PREV_LINK="gitzilla-prev/pre-push" # runs the moved hook under the name pre-push (basename dispatch)
DRILL_DEFAULT="gitzilla-drill"
APP_PREFIX="gitzilla-"
APP_NAME_MAX=34 # GitHub's limit for a GitHub App name
# Org mode: --org <login>, or a profile whose config (written by an earlier --org run) says MODE=org for that org.
ORG_MODE=0; WORKER_NAME=""; WNAME=()
if [ "$org_set" = 1 ]; then
  ORG_MODE=1
elif [ -n "$GITZILLA_PROFILE" ] && [ "${MODE:-}" = org ] && [ "org-$(wd_lc "${ORG:-}")" = "$GITZILLA_PROFILE" ]; then
  ORG_MODE=1; ORG_LOGIN="$(wd_lc "$ORG")"
fi
if [ "$ORG_MODE" = 1 ]; then
  STEPS="prereqs note-key worker github-app repos mirrors launchd self-test"
  WORKER_NAME="gitzilla-$ORG_LOGIN"
  WNAME=(--name "$WORKER_NAME") # on every wrangler deploy / secret call: never the personal Worker "gitzilla"
fi
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR
export GIT_TERMINAL_PROMPT=0

# Output goes through bin/ui.sh: ui_ok / ui_todo / ui_warn / ui_err lines, ui_note / ui_text details, spinners for
# waits. say prints one plain line (blocks of instructions); die prints the error, logs it and exits 1.
say() { ui_spin_stop; printf '%s\n' "$*"; }
die() { ui_err "$*"; wd_log "install: $*"; exit 1; }
need() {
  command -v "$1" >/dev/null 2>&1 && return 0
  case "$1" in
    jq|gh|node|git|openssl) die "missing prerequisite: $1 (with Homebrew:  brew install $1 )" ;;
    *) die "missing prerequisite: $1" ;;
  esac
}
ask_yes() { ui_ask_yes "$@"; }       # <question> [y|n]: Enter takes the default (n), end of input is always no
wait_enter() { ui_wait_enter "$@"; }

# Every failure ends with the exact command that continues the install: the EXIT trap prints it for the step that was
# running (CUR_STEP), or for RESUME_STEP when the fix belongs to an earlier step. resume_cmd <step> builds the command
# for this kind of install (personal, --org <login>, or a named profile).
CUR_STEP=""; RESUME_STEP=""; RELINK=""
relink_cmd() { printf '%s%s' "${GITZILLA_PROFILE:+GITZILLA_PROFILE=$GITZILLA_PROFILE }" "$(wd_cli relink './install.sh --relink')"; }
resume_cmd() {
  local pre
  pre="$(wd_cli install ./install.sh)"
  if [ "$org_set" = 1 ]; then pre="$pre --org $ORG_LOGIN"
  elif [ -n "$GITZILLA_PROFILE" ]; then pre="GITZILLA_PROFILE=$GITZILLA_PROFILE $pre"; fi
  printf '%s --from-step %s' "$pre" "$1"
}
on_exit() {
  local rc=$?
  ui_spin_stop
  if [ "$rc" -ne 0 ] && [ -n "$CUR_STEP" ]; then
    { printf '  %s→%s When that is fixed, continue with:\n' "${UI_CYAN}" "${UI_R}"
      if [ -n "$RELINK" ]; then printf '      %s%s%s\n' "${UI_B}" "$(relink_cmd)" "${UI_R}"
      else printf '      %s%s%s\n' "${UI_B}" "$(resume_cmd "${RESUME_STEP:-$CUR_STEP}")" "${UI_R}"; fi; } >&2
  fi
}
trap on_exit EXIT

# step_why <step>: one line on why the step exists (shown in its header).
step_why() {
  case "$1" in
    prereqs)        echo "checks the tools and accounts this needs" ;;
    note-key)       echo "the key that signs a note for each of your pushes" ;;
    worker)         echo "deploys your alert service to Cloudflare" ;;
    github-app)     echo "lets GitHub report every push to that service" ;;
    hook)           echo "sends the signed note whenever you push" ;;
    repos)          echo "lists the repositories to watch" ;;
    mirrors)        echo "keeps a local copy of each repo, so a branch can be put back" ;;
    known-keys)     echo "records the SSH keys on your account today" ;;
    launchd)        echo "schedules the background checks" ;;
    first-rotation) echo "swaps your gh login for a short-lived, read-mostly token" ;;
    self-test)      echo "proves that alerts reach you" ;;
  esac
}
atomic_write() { local tmp="$1.tmp.$$"; cat > "$tmp" && mv -f "$tmp" "$1"; }
fp_of() { ssh-keygen -lf - 2>/dev/null; } # public key line on stdin

require_config() {
  [ -n "${GITZILLA_URL:-}" ] && [ -n "${OWNER:-}" ] || { RESUME_STEP=worker; die "no config ($GITZILLA_CONFIG_DIR/config): run the worker step first"; }
  # configs written before APP_NAME / DRILL_REPO existed get the defaults
  APP_NAME="${APP_NAME:-$(app_name_for "$OWNER")}"
  DRILL_REPO="${DRILL_REPO:-$DRILL_DEFAULT}"
}

# app_name_for <login>: GitHub App names are globally unique, so the app is per user:
# gitzilla-<lower-cased login>, cut to GitHub's 34-char limit (and no trailing hyphen after the cut).
app_name_for() {
  local n
  n="$APP_PREFIX$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  n="$(printf '%s' "$n" | cut -c1-"$APP_NAME_MAX")"
  while :; do case "$n" in *-) n="${n%-}" ;; *) break ;; esac; done
  printf '%s\n' "$n"
}

# ---------------------------------------------------------------------------------------------------------------
# profile_gh_login: a profile's own gh login (bin/lib.sh exports GH_CONFIG_DIR=<profile config>/gh in a profile), so
# its gh calls (repo list, the restore push-permission check) never use the personal login: a fine-grained token has
# one resource owner, and the personal one (the user) cannot see an org's private repos. The admin creates a READ-ONLY
# fine-grained token owned by the org; it is read hidden and given to `gh auth login --with-token` on stdin, stored by
# gh in GH_CONFIG_DIR only (--insecure-storage: hosts.yml there, mode 600, never the macOS keychain entry the personal
# login uses for the same account). Never in argv, the log or any other file. A login already there is kept unless the
# admin types replace (an expired token: gh auth status fails, so it is asked for again).
GH_TOKEN_RE='^github_pat_[A-Za-z0-9_]{20,255}$'
# personal_gh_ok: gh auth status for the personal login (gh's default store: GH_CONFIG_DIR unset), bounded.
personal_gh_ok() { wd_timeout "${GITZILLA_GH_TIMEOUT:-15}" env -u GH_CONFIG_DIR "$GH" auth status >/dev/null 2>&1; }
profile_gh_login() {
  local ans tok owner="${ORG_LOGIN:-the account this profile watches}"
  { mkdir -p "$GH_CONFIG_DIR" && chmod 700 "$GH_CONFIG_DIR"; } || die "cannot create $GH_CONFIG_DIR"
  if "$GH" auth status >/dev/null 2>&1 </dev/null; then
    ui_ok "gh: profile $GITZILLA_PROFILE has its own login ($GH_CONFIG_DIR)."
    printf '  %s→%s Press Enter to keep it, or type replace to give it a new token: ' "${UI_CYAN}" "${UI_R}"
    read -r ans || { echo; ans=""; }
    [ "$ans" = replace ] || return 0
  fi
  ui_todo "Profile $GITZILLA_PROFILE needs its own READ-ONLY GitHub token (your personal gh login cannot see the"
  ui_text "private repos of $owner). The token page opens in your browser. Create a fine-grained token:"
  ui_text "  Token name        : gitzilla $GITZILLA_PROFILE (read-only)"
  ui_text "  Resource owner    : $owner   (the organization, NOT your user)"
  ui_text "  Expiration        : your choice; when it expires, rerun:"
  ui_cmd  "                    GITZILLA_PROFILE=$GITZILLA_PROFILE GITZILLA_INSTALL_STOP_AFTER=prereqs ./install.sh --from-step prereqs"
  ui_text "  Repository access : All repositories"
  ui_text "  Permissions       : Repository > Contents: Read-only"
  ui_text "                      Repository > Metadata: Read-only"
  ui_text "                      NOTHING else. Grant no write permission of any kind (no Contents: Read and write, no"
  ui_text "                      Administration, no Workflows): no credential gitzilla stores may be able to push."
  ui_note "If the organization requires approval of fine-grained tokens, an owner must approve it before it works."
  "$OPEN" "https://github.com/settings/personal-access-tokens/new" >/dev/null 2>&1 || true
  printf '  %s→%s Paste the token (github_pat_..., input hidden): ' "${UI_CYAN}" "${UI_R}"
  if read -rs tok; then echo; else echo; tok=""; fi
  if ! [[ $tok =~ $GH_TOKEN_RE ]]; then
    tok=""; die "that is not a fine-grained token (github_pat_...); rerun --from-step prereqs"
  fi
  # the personal gh login (its own store, no GH_CONFIG_DIR) before and after: the profile login must not disturb it
  local pers_before=0
  personal_gh_ok && pers_before=1
  if ! printf '%s' "$tok" | "$GH" auth login --hostname github.com --with-token --insecure-storage >/dev/null 2>&1; then
    tok=""; die "gh auth login with that token failed (expired, not approved by the org, or mistyped); rerun --from-step prereqs"
  fi
  tok=""
  if [ "$pers_before" = 1 ] && ! personal_gh_ok; then
    echo
    ui_warn "WARNING: your PERSONAL gh login worked before this step and fails now. The org token must not have"
    ui_text "replaced it, but it looks like it did. Restore the personal login (no GITZILLA_PROFILE):"
    ui_cmd "bin/rotate gh        (or: gh auth login)"
    ui_text "and check with:"
    ui_cmd "gh auth status"
    echo
    wd_log "install: personal gh login failing after the $GITZILLA_PROFILE gh login"
  fi
  "$GH" auth status >/dev/null 2>&1 </dev/null || die "gh in profile $GITZILLA_PROFILE is still not logged in; rerun --from-step prereqs"
  ui_ok "gh: profile $GITZILLA_PROFILE logged in with its own read-only token (stored by gh in $GH_CONFIG_DIR)"
}

# protected_dir_check: macOS privacy protection (TCC) stops background jobs from reading Documents, Desktop, Downloads
# and iCloud / cloud-storage folders, so the launchd jobs of a clone kept there fail on every run with "Operation not
# permitted" while everything started from Terminal (this installer, the hook) works. Refuse such a place before
# anything is set up. GITZILLA_ALLOW_PROTECTED_DIR=1 skips the check (a Mac whose /bin/bash was given access).
protected_dir_check() {
  [ "${GITZILLA_ALLOW_PROTECTED_DIR:-}" = 1 ] && return 0
  local real home d hit=""
  real="$(cd "$here" && pwd -P)" || return 0
  home="$(cd "$HOME" 2>/dev/null && pwd -P)" || return 0
  for d in Documents Desktop Downloads "Library/Mobile Documents" Library/CloudStorage; do
    case "$real/" in "$home/$d/"*) hit="~/$d" ;; esac
  done
  [ -n "$hit" ] || return 0
  ui_err "gitzilla is in $hit ($real)."
  { ui_text "macOS does not let background jobs read that folder, so the scheduled checks would fail on every"
    ui_text "run. Move the folder somewhere else in your home folder, then start again from there:"
    ui_cmd "mv \"$real\" \"$home/gitzilla\" && cd \"$home/gitzilla\" && $(resume_cmd "${CUR_STEP:-prereqs}")"
  } >&2
  wd_log "install: clone is in a folder macOS protects ($hit)"
  CUR_STEP="" # the command above is the way forward
  exit 1
}

step_prereqs() {
  local c
  protected_dir_check
  for c in git jq curl openssl ssh-keygen node plutil awk sed; do need "$c"; done
  for c in "$GH" "$NPM" "$NPX" "$OPEN" "$LAUNCHCTL"; do need "$c"; done
  [ -d "$SECRETIVE_APP" ] || die "Secretive is not installed ($SECRETIVE_APP). Get it from https://github.com/maxgoedjen/secretive (or: brew install --cask secretive), then set up your GitHub SSH key in it (README: \"Secretive SSH setup\")"
  [ -f "$here/worker/package.json" ] || die "worker/ not found next to install.sh"
  if [ -n "$GITZILLA_PROFILE" ]; then
    profile_gh_login
  else
    "$GH" auth status >/dev/null 2>&1 || die "the GitHub CLI (gh) is not logged in: run  gh auth login  first"
  fi
  local ghauth="$HOME/.ssh/github-auth.pub"
  if [ ! -s "$ghauth" ] || ! head -n1 "$ghauth" | grep -Eq "$KEY_RE"; then
    ui_err "~/.ssh/github-auth.pub (your Secretive GitHub authentication key) is missing or not a public key."
    cat >&2 <<'EOF'
    1. In Secretive click "+", name the key  github-auth  (Require authentication: Touch ID).
    2. Save its public key as ~/.ssh/github-auth.pub ("Copy Public Key", then  pbpaste > ~/.ssh/github-auth.pub ).
    3. Add it at https://github.com/settings/keys as an Authentication key.
    4. In ~/.ssh/config:
         Host github.com
           IdentityAgent ~/Library/Containers/com.maxgoedjen.Secretive.SecretAgent/Data/socket.ssh
           IdentityFile ~/.ssh/github-auth.pub
           IdentitiesOnly yes
    5. Check with  ssh -T git@github.com  (README: "Secretive SSH setup").
EOF
    wd_log "install: prereqs: ~/.ssh/github-auth.pub missing"
    exit 1
  fi
  local signers
  signers="$(wd_allowed_signers)"
  if [ ! -f "$signers" ]; then
    ui_warn "WARNING: no allowed-signers file at $signers (git config gpg.ssh.allowedSignersFile, else"
    ui_text "~/.config/git/allowed_signers). The unsigned-commit check then treats every commit as unsigned, so every"
    ui_text "push without a note (even one of yours) turns into a red alert. Set up commit signing first: README, \"Commit signing\"."
  fi
  ui_ok "prerequisites ok"
}

step_note_key() {
  mkdir -p "$GITZILLA_CONFIG_DIR" || die "cannot create $GITZILLA_CONFIG_DIR"
  if [ -s "$PUBFILE" ] && head -n1 "$PUBFILE" | grep -Eq "$KEY_RE" && head -n1 "$PUBFILE" | fp_of >/dev/null; then
    ui_ok "push-note public key already present: $(head -n1 "$PUBFILE" | fp_of)"
    return 0
  fi
  ui_todo "Create the note key in Secretive (it opens now):"
  cat <<'EOF'
    1. Open Secretive, click "+", name it  push-note
    2. Authentication: choose "Not Required" (the pre-push hook must send a note without a Touch ID prompt;
       the key only proves that a note came from this Mac, it cannot push code)
    3. Click the new key, then "Copy Public Key" (the clipboard now holds one line)
EOF
  if [ "$ORG_MODE" = 1 ]; then
    ui_text "For the $ORG_LOGIN organization use the SAME push-note key as your personal gitzilla (in Secretive click"
    ui_text "push-note, then \"Copy Public Key\"); create it as above only if you have none. It becomes the org Worker's"
    ui_text "admin key (ADMIN_PUBKEYS), and it must be an ECDSA (ecdsa-sha2-nistp256) Secretive key."
  fi
  "$OPEN" "$SECRETIVE_APP" >/dev/null 2>&1 || true
  # a wrong clipboard is asked again (3 tries): copying the key is easy to miss
  local line err tries=0
  while :; do
    wait_enter "Press Enter when the public key is on the clipboard."
    line="$("$PBPASTE" 2>/dev/null | head -n1)"; err=""
    if ! printf '%s\n' "$line" | grep -Eq "$KEY_RE"; then err="the clipboard does not hold a public key line"
    elif ! printf '%s\n' "$line" | fp_of >/dev/null; then err="ssh-keygen cannot parse that key"
    else case "$line" in ssh-rsa*) err="use an ECDSA (Secretive) key, not RSA" ;; esac; fi
    [ -n "$err" ] || break
    tries=$((tries + 1))
    [ "$tries" -lt 3 ] || die "$err"
    ui_warn "$err. In Secretive click push-note, then \"Copy Public Key\", and try again."
  done
  printf '%s\n' "$line" | atomic_write "$PUBFILE" || die "cannot write $PUBFILE"
  ui_ok "saved $PUBFILE: $(printf '%s\n' "$line" | fp_of)"
}

wrangler_tokens_left() { # prints the offending files
  local f
  for f in "$HOME/.wrangler/config/default.toml" "$HOME/Library/Preferences/.wrangler/config/default.toml" \
           ${XDG_CONFIG_HOME:+"$XDG_CONFIG_HOME/.wrangler/config/default.toml"}; do
    [ -f "$f" ] && grep -Eq 'oauth_token|refresh_token|api_token' "$f" && printf '%s\n' "$f"
  done
  return 0
}

# worker_die <msg>: log out of wrangler (best effort), report any credential still on disk, then die.
worker_die() {
  local left
  ( cd "$WORKER_DIR" && "$NPX" wrangler logout ) >/dev/null 2>&1
  left="$(wrangler_tokens_left | tr '\n' ' ')"
  [ -z "$left" ] || set -- "$1 (wrangler credentials remain in: $left- delete them)"
  die "$1"
}

step_index() { # name -> 1-based index in STEPS, 0 if unknown
  local n=0 x
  for x in $STEPS; do n=$((n + 1)); [ "$x" = "$1" ] && { echo "$n"; return; }; done
  echo 0
}

# check_call_numbers <comma-separated list>: 1-5 numbers, each +E164 (^\+[1-9][0-9]{6,14}$). Sets CALL_ERR (which
# never contains the input) and returns 1 on failure. Builtins only, so the numbers never reach argv.
check_call_numbers() {
  local rest="$1," x n=0 re='^\+[1-9][0-9]{6,14}$'
  CALL_ERR=""
  while [ -n "$rest" ]; do
    x="${rest%%,*}"; rest="${rest#*,}"; n=$((n + 1))
    [[ $x =~ $re ]] || { CALL_ERR="invalid phone number #$n: use +E164 (a + then the country code and number, e.g. +14155550100), comma-separated"; return 1; }
  done
  [ "$n" -le 5 ] || { CALL_ERR="too many phone numbers: at most 5"; return 1; }
  return 0
}

# Validators for ask_hidden_valid: 0 if the answer is acceptable, else 1 with CHECK_ERR set (never holding the input).
check_slack_url() {
  CHECK_ERR="the Slack webhook URL must start with https://"
  case "$1" in ''|https://*) return 0 ;; esac
  return 1
}
check_call_input() { # empty = skip calls
  local v="${1// /}"
  [ -z "$v" ] && return 0
  check_call_numbers "$v" || { CHECK_ERR="$CALL_ERR"; return 1; }
}
check_call_token() {
  local tre='^tk_[A-Za-z0-9]{29}$'
  CHECK_ERR="invalid ntfy access token: it must be tk_ followed by 29 letters or digits (ntfy.sh > Account > Access tokens)"
  [[ $1 =~ $tre ]]
}

# ask_hidden_valid <prompt> <check-fn>: reads a hidden answer into ASK_VAL until <check-fn> accepts it, at most 3
# tries (a mistyped answer is asked again, since the one-time secrets are already on screen). End of input on the
# first try is an empty answer. The third refusal, or end of input after a refusal, gives up: the WEBHOOK_SECRET and
# NTFY_TOPIC just printed were never put, so the message says to rerun the step and rotate.
ask_hidden_valid() {
  local n=0 why
  ASK_VAL=""
  while :; do
    n=$((n + 1))
    printf '%s' "$1"
    if read -rs ASK_VAL; then echo; else
      ASK_VAL=""; echo
      [ "$n" -eq 1 ] || { why="$CHECK_ERR (no answer after it)"; break; }
    fi
    "$2" "$ASK_VAL" && return 0
    [ "$n" -lt 3 ] || { why="$CHECK_ERR (3 tries)"; break; }
    ui_warn "$CHECK_ERR. Try again."
  done
  ASK_VAL=""
  worker_die "$why. The WEBHOOK_SECRET and NTFY_TOPIC shown above are not saved: rerun ./install.sh --from-step worker and type rotate (when asked) to get new ones"
}

# admin_pubkey: the push-note key as the org Worker's ADMIN_PUBKEYS value ("ecdsa-sha2-nistp256 <base64>", comment
# dropped). The Worker trusts no admin key at all when that value is malformed (it fails closed), so the file must hold
# exactly one ecdsa-sha2-nistp256 key line that ssh-keygen can read. Returns 1 otherwise.
admin_pubkey() {
  local n line t b _rest re='^[A-Za-z0-9+/]+={0,2}$'
  n="$(grep -c . "$PUBFILE" 2>/dev/null)"
  [ "$n" = 1 ] || return 1
  line="$(grep . "$PUBFILE")"
  read -r t b _rest <<< "$line"
  [ "$t" = ecdsa-sha2-nistp256 ] && [[ $b =~ $re ]] || return 1
  printf '%s %s\n' "$t" "$b" | fp_of >/dev/null || return 1
  printf '%s %s\n' "$t" "$b"
}

# WORKER_DIR: the wrangler project that npm and wrangler run in (they write node_modules and .wrangler there).
# worker_dir_init picks it: worker/ itself in a clone; a copy in $STATE/worker-build when gitzilla runs from a package
# (a Homebrew keg is replaced on every upgrade and is not ours to write into) or from a folder this user cannot write.
# The copy's sources are refreshed on every run; its node_modules are kept (npm ci decides whether they are current).
WORKER_DIR="$here/worker"
worker_dir_init() {
  local mode="${GITZILLA_WORKER_BUILD:-}" f
  if [ -z "$mode" ]; then
    case "$(cd "$here" && pwd -P)" in
      */Cellar/*) mode=copy ;;
      *) if [ -w "$here/worker" ]; then mode=inplace; else mode=copy; fi ;;
    esac
  fi
  if [ "$mode" != copy ]; then WORKER_DIR="$here/worker"; return 0; fi
  WORKER_DIR="$STATE/worker-build"
  mkdir -p "$WORKER_DIR/src" || die "cannot create $WORKER_DIR"
  find "$WORKER_DIR/src" -mindepth 1 -delete 2>/dev/null
  cp -R "$here/worker/src/." "$WORKER_DIR/src/" || die "cannot copy the Worker sources to $WORKER_DIR"
  for f in package.json package-lock.json wrangler.toml; do
    cp "$here/worker/$f" "$WORKER_DIR/$f" || die "cannot copy worker/$f to $WORKER_DIR"
  done
}

# in_worker <command...>: run it in the wrangler project.
in_worker() { ( cd "$WORKER_DIR" && "$@" ); }

# put_secret <NAME>: the value on stdin goes to `wrangler secret put` on its stdin ("${WNAME[@]}": --name
# gitzilla-<org> in org mode, nothing for the personal Worker). wrangler's progress output is dropped; what it says on
# failure (stderr, held in memory only) is shown.
put_secret() {
  local err
  err="$(cd "$WORKER_DIR" && "$NPX" wrangler secret put "$1" "${WNAME[@]}" 2>&1 >/dev/null)" && return 0
  ui_spin_stop
  printf '%s\n' "$err" | tail -n 8 | sed 's/^/    /' >&2
  return 1
}

step_worker() {
  # a plain profile has no Worker of its own: without --name, deploy / secret put would hit the personal Worker "gitzilla"
  [ -z "$GITZILLA_PROFILE" ] || [ "$ORG_MODE" = 1 ] || die "profile $GITZILLA_PROFILE: the worker step is not available in a profile yet (it would deploy over the personal Worker 'gitzilla' and replace its secrets); Worker deploys for an org profile come with ./install.sh --org <org-login>. Nothing changed. If this profile already has a config for its own Worker in $GITZILLA_CONFIG_DIR/config, continue with: GITZILLA_PROFILE=$GITZILLA_PROFILE ./install.sh --from-step github-app"
  [ -s "$PUBFILE" ] || { RESUME_STEP=note-key; die "no $PUBFILE: run the note-key step first"; }
  worker_dir_init
  local owner pub out url rc put wsec topic slack nums ctok left last mode=fresh ans drill app tz admin="" orgvars=() wdel="" wf=""
  if [ "$ORG_MODE" = 1 ]; then
    owner="$ORG_LOGIN"
    admin="$(admin_pubkey)" || { RESUME_STEP=note-key; die "the push-note key ($PUBFILE) must be exactly one ecdsa-sha2-nistp256 (Secretive) public key line: it becomes the org Worker's ADMIN_PUBKEYS, and the Worker trusts no admin key at all when that value is malformed. Fix it with --from-step note-key. Nothing deployed."; }
    # pushes whose every commit GitHub's web UI made: orange (default) or silent (never a forced push)
    wf="${GITZILLA_WEB_FLOW:-${WEB_FLOW:-orange}}"
    case "$wf" in orange|silent) ;; *) die "GITZILLA_WEB_FLOW must be orange or silent, not '$wf'. Nothing deployed." ;; esac
    orgvars=(--var "MODE:org" --var "ORG:$ORG_LOGIN" --var "WEB_FLOW:$wf" --var "ADMIN_PUBKEYS:$admin")
    wdel=" --name $WORKER_NAME"
  else
    owner="${OWNER:-$("$GH" api user --jq .login 2>/dev/null)}"
  fi
  [ -n "$owner" ] || die "cannot determine the GitHub login (gh api user)"
  app="$(app_name_for "$owner")"
  drill="${GITZILLA_DRILL_REPO:-${DRILL_REPO:-$DRILL_DEFAULT}}"
  case "$drill" in ''|.|..|*[!A-Za-z0-9._-]*) die "invalid drill repo name '$drill' (GITZILLA_DRILL_REPO: a repository name, no owner)" ;; esac
  tz="${GITZILLA_ALERT_TZ:-${ALERT_TZ:-}}"
  if [ -z "$tz" ]; then
    tz="$(readlink "${GITZILLA_LOCALTIME:-/etc/localtime}" 2>/dev/null)"
    case "$tz" in *zoneinfo/*) tz="${tz##*zoneinfo/}" ;; *) tz="" ;; esac
  fi
  case "$tz" in ''|/*|*..*|*[!A-Za-z0-9_+/-]*) [ -z "$tz" ] || say "note: '$tz' is not a time-zone name; alerts use UTC"; tz=UTC ;; esac
  pub="$(head -n1 "$PUBFILE")"
  last="$(cat "$STEPFILE" 2>/dev/null)"
  if [ -f "$GITZILLA_CONFIG_DIR/config" ] || { [ -n "$last" ] && [ "$(step_index "$last")" -ge "$(step_index worker)" ]; }; then
    ui_text "The Worker secrets already exist. Regenerating them breaks the GitHub App webhook (its secret must be"
    ui_text "edited by hand) and the phone subscription."
    printf '  %s→%s Press Enter to KEEP them (redeploy only), or type rotate to regenerate: ' "${UI_CYAN}" "${UI_R}"
    read -r ans || ans=""
    if [ "$ans" = "rotate" ]; then mode=rotate; else mode=keep; fi
  fi
  out="$(mktemp)" || die "mktemp failed"
  ui_run "installing the Worker's build tools (npm ci, about a minute the first time)" in_worker "$NPM" ci \
    || { ui_tail; rm -f "$out"; worker_die "worker build/deploy failed (npm ci in worker/)"; }
  ui_ok "Worker build tools installed"
  ui_todo "Cloudflare sign-in: a browser window opens. Sign in (or create a free account) and click Allow."
  ui_note "Then the Worker is deployed; wrangler's own output follows."
  (
    cd "$WORKER_DIR" || exit 1
    "$NPX" wrangler login || exit 1
    if [ "$ORG_MODE" = 1 ]; then
      "$NPX" wrangler deploy "${WNAME[@]}" --var "ALERT_TZ:$tz" "${orgvars[@]}" 2>&1 | tee "$out"
    else
      "$NPX" wrangler deploy --var "NOTE_PUBKEY:$pub" --var "ALERT_TZ:$tz" 2>&1 | tee "$out"
    fi
    exit "${PIPESTATUS[0]}"
  ) || { rm -f "$out"; worker_die "worker build/deploy failed"; }
  url="$(grep -Eo 'https://[A-Za-z0-9.-]+\.workers\.dev' "$out" | head -n1)"
  rm -f "$out"
  [ -n "$url" ] || worker_die "could not find the workers.dev URL in the deploy output"

  if [ "$mode" = keep ]; then
    ui_ok "keeping the existing secrets (no secret put)"
  else
    wsec="$(openssl rand -hex 32)"
    topic="wd-$(openssl rand -hex 16)"
    ui_ok "Worker deployed at $url"
    say ""
    ui_todo "Save these two values now: they are shown once and never stored on this Mac."
    say ""
    ui_text "WEBHOOK_SECRET (shown once; you paste it into the GitHub App form in the github-app step):"
    ui_text "  ${UI_B}$wsec${UI_R}"
    ui_text "NTFY_TOPIC (shown once; subscribe to it in the ntfy app on your phone):"
    ui_text "  ${UI_B}$topic${UI_R}"
    ui_note "In the ntfy app: + → Subscribe to topic → paste the topic. Do it now, so the test alerts reach you."
    say ""
    ui_text "Where else should alerts go? Each answer is hidden as you type or paste; Enter skips it."
    ask_hidden_valid "  ${UI_CYAN}→${UI_R} Slack incoming-webhook URL, or press Enter to skip Slack (input hidden): " check_slack_url
    slack="$ASK_VAL"; ASK_VAL=""
    ask_hidden_valid "  ${UI_CYAN}→${UI_R} Phone numbers for red-alert calls, comma-separated +E164 (ntfy Pro; Enter to skip) (input hidden): " check_call_input
    nums="${ASK_VAL// /}"; ASK_VAL=""; ctok=""
    if [ -n "$nums" ]; then
      ask_hidden_valid "  ${UI_CYAN}→${UI_R} ntfy access token (tk_...) (input hidden): " check_call_token
      ctok="$ASK_VAL"; ASK_VAL=""
    fi
    ui_spin_start "storing the secrets in your Worker"
    put="WEBHOOK_SECRET, NTFY_TOPIC"
    { printf '%s' "$wsec" | put_secret WEBHOOK_SECRET &&
      printf '%s' "$topic" | put_secret NTFY_TOPIC &&
      # the Worker treats SLACK_WEBHOOK_URL as optional (notify.js posts to Slack only when it is set)
      { [ -z "$slack" ] || { put="$put, SLACK_WEBHOOK_URL"; printf '%s' "$slack" | put_secret SLACK_WEBHOOK_URL; }; } &&
      # calls are optional too (notify.js calls only with a valid token and at least one valid number)
      { [ -z "$nums" ] || { put="$put, NTFY_CALL_NUMBERS, NTFY_CALL_TOKEN"
                            printf '%s' "$nums" | put_secret NTFY_CALL_NUMBERS &&
                            printf '%s' "$ctok" | put_secret NTFY_CALL_TOKEN; }; }
    } || { wsec=""; topic=""; slack=""; nums=""; ctok=""; worker_die "wrangler secret put failed"; }
    ui_ok "stored as Worker secrets: $put"
    if [ -z "$slack" ]; then
      # a rotate keeps any SLACK_WEBHOOK_URL a previous run put, so Slack may still be on
      if [ "$mode" = rotate ]; then
        ui_note "Slack setting unchanged in the Worker; to remove it: npx wrangler secret delete SLACK_WEBHOOK_URL$wdel"
      else
        ui_note "Slack skipped: alerts go to the phone (ntfy) only"
      fi
    fi
    if [ -z "$nums" ]; then
      # a rotate keeps any NTFY_CALL_* secrets a previous run put, so calls may still be on
      if [ "$mode" = rotate ]; then
        ui_note "Call settings unchanged in the Worker; to remove them: npx wrangler secret delete NTFY_CALL_NUMBERS$wdel / NTFY_CALL_TOKEN$wdel"
      else
        ui_note "Calls skipped: red alerts do not ring the phone"
      fi
    fi
    wsec=""; topic=""; slack=""; nums=""; ctok=""
    # Only an app that already exists needs its webhook secret edited; before that the create flow uses the new secret.
    if [ "$mode" = rotate ]; then
      if [ -n "$last" ] && [ "$(step_index "$last")" -ge "$(step_index github-app)" ] || [ -f "$STATE/queue-cursor" ]; then
        : > "$STATE/install-secrets-rotated"
      else
        rm -f "$STATE/install-secrets-rotated"
      fi
    fi
  fi

  ( cd "$WORKER_DIR" && "$NPX" wrangler logout ) >/dev/null 2>&1 || worker_die "wrangler logout failed"
  left="$(wrangler_tokens_left)"
  [ -z "$left" ] || die "wrangler credentials remain in: $left (delete them, then rerun --from-step worker)"

  ( umask 077
    { printf 'OWNER=%q\n' "$owner"
      printf 'GITZILLA_URL=%q\n' "$url"
      printf 'NOTE_PUBKEY_FILE=%q\n' "$PUBFILE"
      printf 'GITZILLA_HOME=%q\n' "$GITZILLA_HOME"
      printf 'APP_NAME=%q\n' "$app"
      printf 'DRILL_REPO=%q\n' "$drill"
      printf 'ALERT_TZ=%q\n' "$tz"
      [ -z "${ORG_WORKERS:-}" ] || printf 'ORG_WORKERS=%q\n' "$ORG_WORKERS" # orgs joined with --join-org
      # rotation intervals set with bin/rotate interval
      [ -z "${ROTATE_GH_DAYS:-}" ] || printf 'ROTATE_GH_DAYS=%q\n' "$ROTATE_GH_DAYS"
      [ -z "${ROTATE_SSH_DAYS:-}" ] || printf 'ROTATE_SSH_DAYS=%q\n' "$ROTATE_SSH_DAYS"
      if [ "$ORG_MODE" = 1 ]; then
        printf 'MODE=org\n'
        printf 'ORG=%q\n' "$ORG_LOGIN"
        printf 'WORKER_NAME=%q\n' "$WORKER_NAME"
        printf 'WEB_FLOW=%q\n' "$wf"
      fi
    } | atomic_write "$GITZILLA_CONFIG_DIR/config" ) || die "cannot write the config"
  chmod 600 "$GITZILLA_CONFIG_DIR/config"
  # shellcheck disable=SC1090
  . "$GITZILLA_CONFIG_DIR/config"
  ui_ok "worker deployed at $GITZILLA_URL; config written"
  if [ "$ORG_MODE" = 1 ]; then
    say ""
    ui_text "The $ORG_LOGIN Worker ($WORKER_NAME) is in org mode; your push-note key is its admin key."
    ui_text "Members join it from their personal gitzilla with:  ./install.sh --join-org $GITZILLA_URL"
    ui_text "Join it yourself the same way (personal install, no GITZILLA_PROFILE), then approve each member with:"
    ui_cmd "GITZILLA_PROFILE=$GITZILLA_PROFILE bin/org approve <login> <fingerprint>"
    org_signers_hint
  fi
}

# org_signers_hint: the org profile verifies commit signatures (deep check, restore target) only against its own
# allowed_signers, never the admin's personal one.
org_signers_hint() {
  local f="$GITZILLA_CONFIG_DIR/allowed_signers"
  say ""
  if wd_org_signers_ok; then
    say "Commit signatures in $ORG_LOGIN's repos are checked against $f ($(grep -cv '^[[:space:]]*\(#\|$\)' "$f" | tr -d ' ') key line(s))."
  else
    say "No $f yet: until it exists the org's deep check skips signatures (the Worker's alert level stands) and"
    say "restore skips every ref with \"no org signers file\". Populate it with the members' commit-signing public keys,"
    say "one line each:"
    say "  <login> namespaces=\"git\" <key type> <base64 key>"
    say "(e.g. from https://api.github.com/users/<login>/ssh_signing_keys, after checking each key with its owner)."
  fi
}

# queue_scan <after> [sha]: signed, paged read of /queue. Sets QMAX (highest seq seen, at least <after>) and QDRILL=1 if
# an event for the drill repo ($DRILL_REPO, any owner, case-insensitive) was seen. With <sha>, also sets QLEVEL and
# QFLAGS to the level (silent, warning, critical) and the comma-separated flags of the event whose new commit is <sha>
# (QLEVEL stays empty while the Worker has not classified that push). Returns 1 if the queue could not be read.
queue_scan() {
  local after="$1" want="${2:-}" d sig msg code next drill row
  drill="$(printf '%s' "${DRILL_REPO:-$DRILL_DEFAULT}" | tr '[:upper:]' '[:lower:]')"
  QMAX="$after"; QDRILL=0; QLEVEL=""; QFLAGS=""
  d="$(mktemp -d)" || return 1
  while :; do
    printf '{"ts":%s}' "$(date +%s)" > "$d/msg"
    sig="$(wd_sign gitzilla-queue "$d/msg")" || { rm -rf "$d"; return 1; }
    msg="$(base64 < "$d/msg" | tr -d '\n')"
    sig="$(printf '%s' "$sig" | base64 | tr -d '\n')"
    code="$("$CURL" --max-time 10 -sS -o "$d/out" -w '%{http_code}' -H "X-Gitzilla-Auth: $msg.$sig" \
            "$GITZILLA_URL/queue?after=$QMAX" 2>/dev/null </dev/null)"
    [ "$code" = "200" ] || { rm -rf "$d"; return 1; }
    jq -e --arg drill "$drill" '[.events[]? | select((.repo // "") | ascii_downcase | endswith("/" + $drill))] | length > 0' \
      "$d/out" >/dev/null 2>&1 && QDRILL=1
    if [ -n "$want" ] && [ -z "$QLEVEL" ]; then
      row="$(jq -r --arg s "$want" '[.events[]? | select(.after == $s)] | .[0] // empty | (.level // "") + " " + ((.flags // []) | join(","))' \
             "$d/out" 2>/dev/null)"
      if [ -n "$row" ]; then QLEVEL="${row%% *}"; QFLAGS="${row#* }"; fi
    fi
    next="$(jq -r '.next' "$d/out" 2>/dev/null)"
    case "$next" in ''|*[!0-9]*) rm -rf "$d"; return 1 ;; esac
    [ "$next" -gt "$QMAX" ] || break
    QMAX="$next"
  done
  rm -rf "$d"
  return 0
}

# urlenc <string>: percent-encoded, for a URL query value.
urlenc() { jq -rn --arg v "$1" '$v|@uri'; }

# app_form_url <new-app page>: GitHub's "new GitHub App" form with every setting but the webhook secret filled in from
# the query string (GitHub accepts no webhook secret there: the person pastes it).
app_form_url() {
  printf '%s?name=%s&url=%s&webhook_active=true&webhook_url=%s&contents=read&metadata=read&events%%5B%%5D=push&public=false\n' \
    "$1" "$(urlenc "$APP_NAME")" "$(urlenc "https://github.com/$OWNER")" "$(urlenc "$GITZILLA_URL/webhook")"
}

# app_settings <where-installable>: the settings the form must show (the fallback when it opened empty).
app_settings() {
  cat <<EOF
      GitHub App name   : $APP_NAME
      Homepage URL      : https://github.com/$OWNER
      Webhook           : Active
      Webhook URL       : $GITZILLA_URL/webhook
      Webhook secret    : the WEBHOOK_SECRET printed in the worker step (shown only once; if you lost it, rerun
                          --from-step worker and type rotate to regenerate the secrets)
      Permissions       : Repository > Contents: Read-only ; Metadata: Read-only (nothing else)
      Subscribe to events: Push (installation events are sent to every app; tick Installation and
                          Installation repositories too if the form lists them)
      Where installable : $1
EOF
}

# drill_push <note|nonote>: clone the drill repo over SSH (one session: wd_ssh_env), add one commit and push it. "note"
# pushes normally, so the global pre-push hook sends the push note; "nonote" pushes with --no-verify (no hook, no
# note: the Worker must alert). Sets DRILL_SHA. Returns 1 with DRILL_ERR set when a git step fails; the caller then
# asks the person to push by hand. The commit is made with the person's own git config (name, signing).
drill_push() {
  local mode="$1" d url flag=""
  DRILL_SHA=""; DRILL_ERR=""
  [ "$mode" = nonote ] && flag="--no-verify"
  d="$(mktemp -d)" || { DRILL_ERR="mktemp failed"; return 1; }
  # shellcheck disable=SC2059
  url="$(printf "$REMOTE_TPL" "$(wd_lc "$OWNER")/$DRILL_REPO")"
  wd_ssh_env
  if ! git clone --quiet "$url" "$d/w" </dev/null >"$d/log" 2>&1; then
    DRILL_ERR="git clone: $(tail -n1 "$d/log" | tr -cd '[:print:]' | cut -c1-160)"; rm -rf "$d"; return 1
  fi
  printf 'gitzilla drill %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$d/w/gitzilla-drill.txt"
  if ! { git -C "$d/w" add gitzilla-drill.txt && git -C "$d/w" commit --quiet -m "gitzilla drill"; } </dev/null >"$d/log" 2>&1; then
    DRILL_ERR="git commit: $(tail -n1 "$d/log" | tr -cd '[:print:]' | cut -c1-160)"; rm -rf "$d"; return 1
  fi
  DRILL_SHA="$(git -C "$d/w" rev-parse HEAD 2>/dev/null)"
  # shellcheck disable=SC2086
  if ! git -C "$d/w" push --quiet $flag origin HEAD </dev/null >"$d/log" 2>&1; then
    DRILL_ERR="git push: $(tail -n1 "$d/log" | tr -cd '[:print:]' | cut -c1-160)"; DRILL_SHA=""; rm -rf "$d"; return 1
  fi
  rm -rf "$d"
  return 0
}

step_github_app() {
  require_config
  local rotated="$STATE/install-secrets-rotated" apps="https://github.com/settings/apps" where="Only on this account"
  # an org's app lives in the organization's settings
  if [ "$ORG_MODE" = 1 ]; then apps="https://github.com/organizations/$OWNER/settings/apps"; where="Only on this account (the $OWNER organization)"; fi
  if [ -f "$rotated" ]; then
    say ""
    ui_todo "The Worker secrets were regenerated. The GitHub App already exists: do NOT create another one."
    cat <<EOF
    1. Edit the EXISTING app's webhook secret at $apps/$APP_NAME/advanced
       (Webhook secret: paste the new WEBHOOK_SECRET printed in the worker step, then Save changes).
    2. Re-subscribe the phone to the new ntfy topic (printed in the worker step).
EOF
    "$OPEN" "$apps/$APP_NAME/advanced" >/dev/null 2>&1 || true
    wait_enter "Press Enter once the webhook secret is updated and the phone is re-subscribed."
  else
    say ""
    if [ "$ORG_MODE" = 1 ]; then
      ui_todo "Create the organization's GitHub App (you must be an owner of $OWNER). The form opens in your"
    else
      ui_todo "Create the GitHub App. The form opens in your"
    fi
    cat <<EOF
    browser with every setting filled in except the secret:
      1. Webhook secret: paste the WEBHOOK_SECRET printed in the worker step
      2. Click "Create GitHub App" at the bottom
      3. On the app's page click "Generate a private key" (GitHub requires one before the app can be
         installed; the file lands in ~/Downloads and is deleted below)
EOF
    if [ "$ORG_MODE" = 1 ]; then
      ui_text "  4. Install the app on the organization $OWNER with access to ALL repositories"
      ui_text "     (Install App > $OWNER > All repositories)"
    else
      ui_text "  4. Install the app on ALL repositories (Install App > Install > All repositories)"
    fi
    say ""
    ui_note "The form should show these settings. If it opened empty, fill them in at $apps/new"
    ui_note "(if the app already exists, edit its webhook secret at $apps/$APP_NAME/advanced instead):"
    app_settings "$where"
    "$OPEN" "$(app_form_url "$apps/new")" >/dev/null 2>&1 || true
    if [ "$ORG_MODE" = 1 ]; then
      wait_enter "Press Enter once the app is created, a key generated and the app installed on all of $OWNER's repos."
    else
      wait_enter "Press Enter once the app is created, a key generated and the app installed on all repos."
    fi
  fi

  local pems=() f tries=0 left
  # GitHub names the download <app-name>.<date>.private-key.pem
  for f in "$HOME"/Downloads/"$APP_NAME".*.private-key*.pem; do [ -e "$f" ] && pems+=("$f"); done
  if [ "${#pems[@]}" -gt 0 ]; then
    ui_todo "Private key file(s) of the $APP_NAME app to delete (GitHub keeps only the public half):"
    for f in "${pems[@]}"; do printf '      %s\n' "$f"; done
    ui_note "gitzilla never uses this file, and anyone who copies it can act as the app."
    # a "no" is asked again (the person may move the file away first); only a third refusal stops the install
    until ask_yes "Delete these $APP_NAME private key files now?" y; do
      left=0
      for f in "${pems[@]}"; do [ -e "$f" ] && left=1; done
      [ "$left" = 1 ] || break
      tries=$((tries + 1))
      [ "$tries" -lt 3 ] || die "private keys must not stay on disk: delete the file(s) listed above (or move them out of ~/Downloads)"
      ui_warn "Setup cannot continue while a private key of the app is in ~/Downloads. Answer y (or press Enter) to"
      ui_text "delete it, or move it out of ~/Downloads yourself and answer again."
    done
    for f in "${pems[@]}"; do [ -e "$f" ] || continue; "$RM" -f -- "$f" || true; done
    ui_ok "private key file(s) deleted"
  else
    ui_note "no $APP_NAME.*.private-key*.pem found in ~/Downloads"
  fi
  for f in "$HOME"/Downloads/"$APP_NAME".*.private-key*.pem; do
    [ -e "$f" ] && die "a private key file is still in ~/Downloads: $f"
  done

  say ""
  if [ "$ORG_MODE" = 1 ] && ! "$GH" repo view "$OWNER/$DRILL_REPO" >/dev/null 2>&1 </dev/null; then
    # the profile's gh token is read-only: the admin creates the drill repo in the org on GitHub
    ui_todo "The drill repo $OWNER/$DRILL_REPO does not exist. The installer and the drill push to it (never to a real repo)."
    ui_text "Create it on GitHub (the profile's gh token is read-only and cannot): owner $OWNER, name $DRILL_REPO, Private,"
    ui_text "  \"Add a README file\" ticked:  https://github.com/organizations/$OWNER/repositories/new"
    "$OPEN" "https://github.com/organizations/$OWNER/repositories/new" >/dev/null 2>&1 || true
    wait_enter "Press Enter once $OWNER/$DRILL_REPO exists."
    "$GH" repo view "$OWNER/$DRILL_REPO" >/dev/null 2>&1 </dev/null \
      || die "$OWNER/$DRILL_REPO is not visible to the profile's gh token: create it (the token's \"All repositories\" access then covers it)"
  fi
  if ! "$GH" repo view "$OWNER/$DRILL_REPO" >/dev/null 2>&1 </dev/null; then
    ui_text "The drill repo $OWNER/$DRILL_REPO does not exist. The installer and the drill push to it (never to a real repo)."
    ask_yes "Create it now as a private repo (gh repo create $OWNER/$DRILL_REPO --private --add-readme)?" y \
      || die "a drill repo is needed: create $OWNER/$DRILL_REPO (or set GITZILLA_DRILL_REPO and rerun --from-step worker)"
    "$GH" repo create "$OWNER/$DRILL_REPO" --private --add-readme --description "throwaway repo for gitzilla drills" \
      </dev/null >/dev/null 2>&1 || die "gh repo create $OWNER/$DRILL_REPO failed; create it by hand on GitHub (private, with a README)"
    ui_ok "created $OWNER/$DRILL_REPO"
  fi
  queue_scan 0 || die "cannot read the Worker queue ($GITZILLA_URL/queue); check the deploy (--from-step worker redeploys it)"
  local base="$QMAX" pushed=0 waited=0
  # the installer pushes the test commit itself; when that fails (or GITZILLA_DRILL_PUSH=manual) the person pushes
  if [ "${GITZILLA_DRILL_PUSH:-auto}" = auto ]; then
    ui_spin_start "pushing a test commit to $OWNER/$DRILL_REPO (Touch ID may ask, for SSH and for signing)"
    if drill_push nonote; then
      pushed=1; ui_ok "test commit ${DRILL_SHA:0:7} pushed to $OWNER/$DRILL_REPO"
    else
      ui_warn "the installer could not push a test commit itself ($DRILL_ERR)"
    fi
  fi
  if [ "$pushed" = 0 ]; then
    ui_todo "Verify: in your drill repo $OWNER/$DRILL_REPO make a commit and push it (any branch)."
    ui_note "(no clone yet?  gh repo clone $OWNER/$DRILL_REPO  or  git clone git@github.com:$OWNER/$DRILL_REPO.git)"
  fi
  if [ "$ORG_MODE" = 1 ]; then
    ui_note "This push raises an orange (🟠) alert on your phone: expected until you have joined the org from your personal"
    ui_note "gitzilla (./install.sh --join-org $GITZILLA_URL) and approved your own key with bin/org approve."
  else
    ui_note "This push raises an orange (🟠) alert on your phone: expected, the hook that sends push notes is installed later."
  fi
  ui_spin_start "Waiting up to ${POLL_TIMEOUT}s for the push to appear in the Worker queue..."
  while :; do
    if queue_scan "$base" && [ "$QDRILL" = 1 ]; then
      ui_ok "push seen in /queue: webhook path works"
      # an existing cursor belongs to the agent: only create one when none exists
      if [ ! -e "$STATE/queue-cursor" ]; then printf '%s\n' "$QMAX" | atomic_write "$STATE/queue-cursor" || die "cannot write queue-cursor"; fi
      rm -f "$rotated"
      return 0
    fi
    [ "$waited" -ge "$POLL_TIMEOUT" ] && break
    sleep "$POLL_INTERVAL"; waited=$((waited + POLL_INTERVAL))
  done
  ui_err "no new push from $OWNER/$DRILL_REPO reached the queue within ${POLL_TIMEOUT}s. The usual causes:"
  { ui_text "• the app's webhook secret is not the WEBHOOK_SECRET from the worker step: edit it at"
    ui_text "  $apps/$APP_NAME/advanced (lost it? --from-step worker, then type rotate)"
    ui_text "• the app is not installed on All repositories: $apps/$APP_NAME/installations"
    ui_text "• the app's webhook is not Active, or its URL is not $GITZILLA_URL/webhook"
    ui_text "The app's Advanced page lists Recent Deliveries with the answer your Worker gave to each."
  } >&2
  wd_log "install: no new push from $OWNER/$DRILL_REPO reached the queue"
  exit 1
}

# render_hook <out>: the standalone hook from hooks/pre-push with the absolute GITZILLA_HOME (bash substitution, so no
# character of the path is special; step_hook already refuses quotes, $, backquotes and backslashes in it).
render_hook() {
  local t
  t="$(cat "$here/hooks/pre-push")" || return 1
  printf '%s\n' "${t//@GITZILLA_HOME@/$GITZILLA_HOME}" > "$1"
}

# install_standalone: write the standalone hook to $HOOK (atomic, mode 755).
install_standalone() {
  local tmp="$HOOK.tmp.$$"
  render_hook "$tmp" || { rm -f "$tmp"; die "cannot render hooks/pre-push"; }
  chmod 755 "$tmp" && mv -f "$tmp" "$HOOK" || { rm -f "$tmp"; die "cannot write $HOOK"; }
}

# step_hook: the global pre-push hook lives in core.hooksPath (read with --includes, so a value from an included
# dotfile counts; set to ~/.config/git/hooks, after a yes, only when it is unset everywhere in the global config).
#   - hook with the polin-guard anchor or our marker: insert / refresh the two note lines (polin-guard scans first);
#   - our standalone hook: re-render it from hooks/pre-push when it differs (a moved checkout);
#   - any other existing hook (after a yes): back it up, move it aside to pre-push.gitzilla-prev and install
#     the standalone hook, which runs it through the symlink gitzilla-prev/pre-push (so it still sees the name
#     pre-push) with the same stdin and arguments and exits with its status. Moving it aside (rather than editing it)
#     works for hooks in any language and any shape. A hook that was not executable stays so: git ignored it, and the
#     standalone hook ignores it too;
#   - no hook: install the standalone hook.
# Also records the absolute node and jq ($GITZILLA_CONFIG_DIR/node-path and jq-path) for hooks run by GUI clients.
# config_home_sync: the config's GITZILLA_HOME (bin/agent finds restore and the scanner through it) follows the folder
# the hook and the LaunchAgents are pointed at. The worker step writes the whole config; this keeps that one line
# right when only the folder changed (a moved clone, a clone replaced by a package).
config_home_sync() {
  local cfg="$GITZILLA_CONFIG_DIR/config" cur
  [ -f "$cfg" ] || return 0
  cur="$( . "$cfg" 2>/dev/null; printf '%s' "${GITZILLA_HOME:-}" )"
  [ "$cur" != "$GITZILLA_HOME" ] || return 0
  ( umask 077; { grep -v '^GITZILLA_HOME=' "$cfg"; printf 'GITZILLA_HOME=%q\n' "$GITZILLA_HOME"; } | atomic_write "$cfg" ) \
    || die "cannot write $cfg"
  chmod 600 "$cfg"
  wd_log "install: config now names $GITZILLA_HOME as the install folder (was ${cur:-unset})"
  ui_ok "config updated: gitzilla now runs from $GITZILLA_HOME"
  [ -z "$cur" ] || ui_note "(it named $cur before)"
}

step_hook() {
  # one global pre-push hook serves every profile; routing notes per profile comes later
  if [ -n "$GITZILLA_PROFILE" ]; then
    ui_note "hook step skipped in profile $GITZILLA_PROFILE: the hook is installed by the personal profile (./install.sh --from-step hook without GITZILLA_PROFILE)"
    return 0
  fi
  case "$GITZILLA_HOME" in *\"*|*\$*|*\`*|*\\*) die "unsupported characters in $GITZILLA_HOME" ;; esac
  [ -f "$here/hooks/pre-push" ] || die "hooks/pre-push not found next to install.sh"
  config_home_sync
  local dir set_path=0 tmp prev link existing
  dir="$(git config --global --includes --get core.hooksPath 2>/dev/null)"
  case "$dir" in "~") dir="$HOME" ;; "~/"*) dir="$HOME/${dir#\~/}" ;; esac
  case "$dir" in
    ""|/*) ;;
    *) die "the global core.hooksPath '$dir' is a relative path (git reads it relative to each repo, so it is not one global hooks directory); set an absolute one, e.g.  git config --global core.hooksPath ~/.config/git/hooks , then rerun --from-step hook; nothing changed" ;;
  esac
  if [ -z "$dir" ]; then
    dir="$HOME/.config/git/hooks"; set_path=1
    ui_text "No global git hooks directory is set. The push note needs a global pre-push hook, so the installer would set"
    ui_cmd "git config --global core.hooksPath $dir"
    ui_text "A global hooks path makes git ignore each repo's own .git/hooks; the installed hook chains to the repo's"
    ui_text ".git/hooks/pre-push itself, but other repo-local hooks (pre-commit, commit-msg, ...) stop running."
    existing="$(ls -A "$dir" 2>/dev/null | tr '\n' ' ')"
    [ -z "$existing" ] || ui_warn "$dir already holds: $existing- these become active too."
    ask_yes "Set core.hooksPath to $dir and install the pre-push hook there?" \
      || die "core.hooksPath not set; nothing changed. To continue, set your own global hooks dir (git config --global core.hooksPath <absolute dir>) and rerun ./install.sh --from-step hook"
  fi
  HOOK="$dir/pre-push"; tmp="$HOOK.tmp.$$"; prev="$dir/$HOOK_PREV_NAME"; link="$dir/$HOOK_PREV_LINK"
  if [ -f "$HOOK" ] && grep -qxF "$HOOK_STANDALONE" "$HOOK"; then
    render_hook "$tmp" || { rm -f "$tmp"; die "cannot render hooks/pre-push"; }
    if cmp -s "$tmp" "$HOOK"; then rm -f "$tmp"; ui_ok "standalone hook already up to date: $HOOK"
    else chmod 755 "$tmp" && mv -f "$tmp" "$HOOK" || { rm -f "$tmp"; die "cannot replace the hook"; }; ui_ok "standalone hook refreshed: $HOOK"; fi
  elif [ -f "$HOOK" ] && { grep -qxF "$HOOK_MARK" "$HOOK" || grep -qxF "$HOOK_ANCHOR" "$HOOK"; }; then
    hook_insert_note || return 1
  elif [ -e "$HOOK" ]; then
    [ -f "$HOOK" ] || die "$HOOK is not a regular file; nothing changed"
    [ ! -e "$prev" ] || die "$prev already exists (a hook chained earlier); merge the two by hand, then rerun --from-step hook; nothing changed"
    ui_text "$HOOK is an existing pre-push hook. The installer moves it to $prev and installs its own hook, which runs"
    ui_text "yours with the same input and arguments (as $link) and blocks the push when yours fails."
    ask_yes "Chain your existing pre-push hook this way?" \
      || die "existing hook left as it is; nothing changed. Add the note line to it by hand (README), or rerun --from-step hook"
    [ -e "$HOOK.bak-gitzilla" ] || cp -p "$HOOK" "$HOOK.bak-gitzilla" || die "cannot back up the hook"
    mv "$HOOK" "$prev" || die "cannot move $HOOK aside"
    mkdir -p "${link%/*}" && ln -sfn "../$HOOK_PREV_NAME" "$link" || die "cannot link $link"
    install_standalone
    if [ -x "$prev" ]; then
      ui_ok "existing hook moved to $prev and chained from the new $HOOK (backup: $HOOK.bak-gitzilla)"
    else
      ui_warn "existing hook moved to $prev; it was not executable, so git never ran it, and it is NOT chained (make it"
      ui_text "executable yourself if you want it to run). Backup: $HOOK.bak-gitzilla"
    fi
  else
    mkdir -p "$dir" || die "cannot create $dir"
    install_standalone
    ui_ok "standalone pre-push hook installed: $HOOK"
  fi
  # a chained hook whose gitzilla-prev/pre-push link went missing (deleted by hand, older install) is linked again
  if [ -e "$prev" ] && [ "$(readlink "$link" 2>/dev/null)" != "../$HOOK_PREV_NAME" ]; then
    [ -d "$link" ] && [ ! -L "$link" ] && die "$link is a directory; remove it, then rerun --from-step hook"
    mkdir -p "${link%/*}" && ln -sfn "../$HOOK_PREV_NAME" "$link" || die "cannot link $link"
    ui_ok "relinked the chained hook: $link -> ../$HOOK_PREV_NAME"
  fi
  record_tool_paths
  if [ "$set_path" = 1 ]; then
    git config --global core.hooksPath "$dir" || die "cannot set core.hooksPath"
    printf '%s\n' "$dir" | atomic_write "$STATE/install-set-hookspath" || die "cannot record install-set-hookspath"
    ui_ok "core.hooksPath set to $dir (recorded in $STATE/install-set-hookspath for uninstall)"
  fi
  return 0
}

# record_tool_paths: absolute node and jq for hooks run with a minimal PATH (GUI git clients).
record_tool_paths() {
  local n j
  # the real binary, never a version-manager shim (a shim may not work from a GUI client or another HOME)
  n="$(node -p process.execPath 2>/dev/null </dev/null)" || n=""
  [ -x "$n" ] || n="$(command -v node 2>/dev/null)"
  j="$(command -v jq 2>/dev/null)"
  # in the config folder, not the install folder: a package upgrade replaces the install folder
  case "$n" in /*) mkdir -p "$GITZILLA_CONFIG_DIR" && printf '%s\n' "$n" | atomic_write "${GITZILLA_NODE_PATH_FILE:-$GITZILLA_CONFIG_DIR/node-path}" || die "cannot write node-path" ;; esac
  case "$j" in /*) mkdir -p "$GITZILLA_CONFIG_DIR" && printf '%s\n' "$j" | atomic_write "$GITZILLA_CONFIG_DIR/jq-path" || die "cannot write jq-path" ;; esac
  return 0
}

# hook_insert_note: a polin-guard-shaped hook (anchor) or one already carrying the marker: insert or refresh the note.
hook_insert_note() {
  local expect cur shape tmp="$HOOK.tmp.$$"
  expect="printf '%s\\n' \"\$input\" | \"$GITZILLA_HOME/bin/note\" \"\$@\" || true"
  if grep -qxF "$HOOK_MARK" "$HOOK"; then
    cur="$(grep -xF -A1 -- "$HOOK_MARK" "$HOOK" | sed -n 2p)"
    if [ "$cur" = "$expect" ]; then ui_ok "hook already contains the push note: $HOOK"; return 0; fi
    [ -e "$HOOK.bak-gitzilla" ] || cp -p "$HOOK" "$HOOK.bak-gitzilla" || die "cannot back up the hook"
    cp -p "$HOOK" "$tmp" || die "cannot copy the hook"
    # replace the next line only if it is a note line; otherwise insert a fresh one and leave that line alone
    shape=0
    case "$cur" in "printf '%s\\n' \"\$input\" | \""*) case "$cur" in *'/bin/note" "$@"'*) shape=1 ;; esac ;; esac
    SHAPE="$shape" EXPECT="$expect" awk -v mark="$HOOK_MARK" '
      skip { skip = 0; if (ENVIRON["SHAPE"] == "1") { print ENVIRON["EXPECT"]; next } else { print ENVIRON["EXPECT"] } }
      { print }
      $0 == mark && !done { skip = 1; done = 1 }
      END { if (skip) print ENVIRON["EXPECT"] }' "$HOOK" > "$tmp" || { rm -f "$tmp"; die "cannot edit the hook"; }
    chmod +x "$tmp"; mv -f "$tmp" "$HOOK" || die "cannot replace the hook"
    ui_ok "hook note path updated (backup: $HOOK.bak-gitzilla)"
    return 0
  fi
  grep -qxF "$HOOK_ANCHOR" "$HOOK" || die "anchor line '$HOOK_ANCHOR' not found in $HOOK; nothing changed"
  [ -e "$HOOK.bak-gitzilla" ] || cp -p "$HOOK" "$HOOK.bak-gitzilla" || die "cannot back up the hook"
  cp -p "$HOOK" "$tmp" || die "cannot copy the hook"
  EXPECT="$expect" awk -v mark="$HOOK_MARK" -v anchor="$HOOK_ANCHOR" '
    { print }
    !done && $0 == anchor { print mark; print ENVIRON["EXPECT"]; done = 1 }' "$HOOK" > "$tmp" || { rm -f "$tmp"; die "cannot edit the hook"; }
  chmod +x "$tmp"
  mv -f "$tmp" "$HOOK" || die "cannot replace the hook"
  ui_ok "hook updated: the push note was added to $HOOK"
  ui_note "your hook as it was is kept (backup: $HOOK.bak-gitzilla)"
}

# repos.txt: "<lower-case slug> public|private" per line, the format reconcile and rotate use (wd_repos_from_gh).
step_repos() {
  require_config
  local json list owner
  owner="$(printf '%s' "$OWNER" | tr '[:upper:]' '[:lower:]')"
  ui_spin_start "asking GitHub for $OWNER's repositories"
  json="$("$GH" repo list "$OWNER" --limit 1000 --json nameWithOwner,visibility 2>/dev/null </dev/null)" || json=""
  ui_spin_stop
  list="$(printf '%s' "$json" | wd_repos_from_gh "$owner" 2>/dev/null | sed '/^$/d' | sort -u)"
  [ -n "$list" ] || die "gh returned no repositories for $OWNER; refusing to write an empty repos.txt"
  mkdir -p "$STATE" || die "cannot create $STATE"
  printf '%s\n' "$list" | atomic_write "$STATE/repos.txt" || die "cannot write repos.txt"
  local n; n="$(printf '%s\n' "$list" | wc -l | tr -d ' ')"
  if [ "$n" = 1 ]; then ui_ok "1 repository listed"; else ui_ok "$n repositories listed"; fi
  [ "$ORG_MODE" = 1 ] && push_sample "$list"
  return 0
}

# push_sample <repos.txt lines>: org mode. Restore needs push access to put a ref back; ask GitHub for a sample of up to
# 3 repos and warn about those this account cannot push to (restore skips them with "no push permission").
push_sample() {
  local slug _vis v no="" hidden="" n=0 err
  err="$(mktemp)" || die "mktemp failed"
  while read -r slug _vis; do
    [ -n "$slug" ] || continue
    n=$((n + 1)); [ "$n" -le 3 ] || break
    v="$(wd_timeout "${GITZILLA_GH_TIMEOUT:-15}" "$GH" api "repos/$slug" --jq '.permissions.push // .permissions.admin' 2>"$err")" || v=no
    v="${v%%$'\n'*}"
    if [ "$v" != true ]; then
      case "$(cat "$err")" in
        *"(HTTP 404)"*|*"(HTTP 403)"*|*"(HTTP 401)"*) hidden="${hidden:+$hidden }$slug" ;;
        *) no="${no:+$no }$slug" ;;
      esac
    fi
  done <<EOF
$1
EOF
  rm -f "$err"
  if [ -n "$hidden" ]; then
    ui_warn "WARNING: the profile's gh token cannot see: $hidden. Restore skips such repos with \"repo not visible to org"
    ui_text "token\": give the token access to all of the organization's repositories (rerun --from-step prereqs, type replace)."
  fi
  if [ -n "$no" ]; then
    ui_warn "WARNING: your account cannot push to: $no (sample of $((n > 3 ? 3 : n)) repos). Restore skips such repos with"
    ui_text "\"no push permission\": an org owner must give you push access (and the right to bypass branch protection)."
  elif [ -z "$hidden" ]; then
    ui_ok "push access checked on a sample of repos: ok"
  fi
}

# mirror_one <slug>: create or update the bare mirror of one repo. On failure sets MIRROR_ERR (git's last line).
mirror_one() {
  local slug="$1" m url log rc=0
  MIRROR_ERR=""
  m="$(mirror_path "$slug")"
  log="$(mktemp)" || { MIRROR_ERR="mktemp failed"; return 1; }
  if [ -d "$m" ]; then
    wd_mirror_harden "$m" >"$log" 2>&1 || rc=1
    git -C "$m" fetch --quiet --prune </dev/null >>"$log" 2>&1 || rc=1
  else
    mkdir -p "$(dirname "$m")"
    # shellcheck disable=SC2059
    url="$(printf "$REMOTE_TPL" "$slug")"
    if git clone --mirror --quiet "$url" "$m" </dev/null >"$log" 2>&1; then
      wd_mirror_harden "$m" >>"$log" 2>&1 || rc=1
    else
      rm -rf "$m"; rc=1
    fi
  fi
  [ "$rc" = 0 ] || MIRROR_ERR="$(grep -v '^[[:space:]]*$' "$log" | tail -n1 | tr -cd '[:print:]' | cut -c1-160)"
  rm -f "$log"
  return "$rc"
}

step_mirrors() {
  [ -s "$STATE/repos.txt" ] || { RESUME_STEP=repos; die "no $STATE/repos.txt: run the repos step first"; }
  local slug _vis _rest why failed="" still="" total i=0 nfail=0 reasons
  total="$(grep -cvE '^[[:space:]]*(#|$)' "$STATE/repos.txt")"
  reasons="$(mktemp)" || die "mktemp failed"
  wd_ssh_env
  ui_note "Every repo is copied over one SSH connection: approve Touch ID when it asks. A large account takes a few minutes."
  while read -r slug _vis _rest; do
    case "$slug" in ''|\#*) continue ;; esac
    i=$((i + 1))
    ui_spin_start "[$i/$total] $slug"
    mirror_one "$slug" || { failed="$failed $slug"; nfail=$((nfail + 1)); }
  done < "$STATE/repos.txt"
  ui_spin_stop
  # One more try for the failures: when the shared SSH connection drops, every later repo needs its own Touch ID and
  # fails if that is not approved in time. The retry opens a new connection (one more Touch ID).
  if [ -n "$failed" ]; then
    ui_warn "$nfail of $total repos could not be copied. Trying those again: approve Touch ID if it asks."
    for slug in $failed; do
      ui_spin_start "[again] $slug"
      mirror_one "$slug" || { still="$still $slug"; printf '%s\t%s\n' "$slug" "$MIRROR_ERR" >> "$reasons"; }
    done
    ui_spin_stop
  fi
  if [ -n "$still" ]; then
    ui_err "mirror failures: these repos could not be copied (git's message in brackets):"
    while IFS=$'\t' read -r slug why; do printf '      %s  [%s]\n' "$slug" "${why:-no message from git}" >&2; done < "$reasons"
    rm -f "$reasons"
    { ui_text "\"Permission denied (publickey)\" or \"agent refused operation\" means a Touch ID request was not approved"
      ui_text "in time. The repos already copied are kept: the next run only updates them and copies the rest."
    } >&2
    wd_log "install: some mirrors failed"
    exit 1
  fi
  rm -f "$reasons"
  if [ "$total" = 1 ]; then ui_ok "1 repository mirrored in $STATE/mirrors"; else ui_ok "$total repositories mirrored in $STATE/mirrors"; fi
  # The single trust point: baseline every mirrored repo (needs the mirrors, so it runs after them).
  ui_run "recording each repo's branches as they are today (the baseline later pushes are compared with)" "$RECONCILE" seed \
    || { ui_tail; die "reconcile seed failed"; }
  ui_ok "mirrors ready and seeded"
}

step_known_keys() {
  require_config
  local kk="$STATE/known-keys.txt" owner tmp auth sign line fp k
  if [ -f "$kk" ]; then ui_ok "known-keys.txt already exists; leaving it alone"; return 0; fi
  owner="$(printf '%s' "$OWNER" | tr '[:upper:]' '[:lower:]')"
  tmp="$(mktemp -d)" || die "mktemp failed"
  fetch() { # url outfile
    local code
    code="$("$CURL" --max-time 15 -sS -o "$2" -w '%{http_code}' "$1" 2>/dev/null </dev/null)"
    [ "$code" = "200" ]
  }
  ui_spin_start "reading the SSH keys GitHub lists for $OWNER"
  fetch "https://github.com/$owner.keys" "$tmp/auth.out" || { rm -rf "$tmp"; die "cannot fetch https://github.com/$owner.keys"; }
  fetch "https://api.github.com/users/$owner/ssh_signing_keys?per_page=100" "$tmp/sign.out" \
    || { rm -rf "$tmp"; die "cannot fetch the signing keys"; }
  jq -e 'type == "array"' "$tmp/sign.out" >/dev/null 2>&1 || { rm -rf "$tmp"; die "signing keys response is not a JSON array"; }
  sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' "$tmp/auth.out" | grep -E "$KEY_RE" | awk '{print $1" "$2}' > "$tmp/auth.keys"
  jq -r '.[] | (.key // empty)' "$tmp/sign.out" | grep -E "$KEY_RE" | awk '{print $1" "$2}' > "$tmp/sign.keys"
  ui_spin_stop

  ui_todo "Check these keys. GitHub currently lists them for $OWNER, and they become the trusted baseline:"
  ui_text "any other key that appears on your account later is an alert."
  say "Authentication keys:"
  while IFS= read -r line; do printf '  %s\n' "$(printf '%s\n' "$line" | fp_of)"; done < "$tmp/auth.keys"
  say "Signing keys:"
  jq -r '.[] | select(.key != null) | ((.key | split(" ") | .[0:2] | join(" ")) + "\t" + ((.title // "") | gsub("[\\t\\n\\r]"; " ")))' \
    "$tmp/sign.out" > "$tmp/sign.tsv" 2>/dev/null
  local ktab=$'\t' ttl
  while IFS="$ktab" read -r line ttl; do
    [ -n "$line" ] || continue
    ttl="$(printf '%s' "$ttl" | tr -cd '[:print:]')"
    printf '  %s  [title: %s]\n' "$(printf '%s\n' "$line" | fp_of)" "$ttl"
  done < "$tmp/sign.tsv"
  say "Keys on this Mac, for comparison:"
  local ghauth="$HOME/.ssh/github-auth.pub" sk
  [ -f "$ghauth" ] && say "  github-auth.pub : $(head -n1 "$ghauth" | fp_of)"
  sk="$(git config --global --includes --get user.signingkey 2>/dev/null)"
  if [ -n "$sk" ]; then
    case "$sk" in
      key::*) line="${sk#key::}" ;;
      ssh-*|ecdsa-*|sk-*) line="$sk" ;;
      *) sk="${sk/#\~/$HOME}"; line="$(head -n1 "$sk" 2>/dev/null)" ;;
    esac
    [ -n "$line" ] && say "  signing key     : $(printf '%s\n' "$line" | fp_of)"
  fi
  [ -f "$ghauth" ] || { rm -rf "$tmp"; die "$ghauth not found; cannot confirm the authentication key"; }
  k="$(head -n1 "$ghauth" | awk '{print $1" "$2}')"
  grep -qxF "$k" "$tmp/auth.keys" || { rm -rf "$tmp"; die "~/.ssh/github-auth.pub is not an authentication key on GitHub; refusing to trust this list"; }
  say ""
  # the whole word, on purpose: this is the one trust decision. A plain "y" is asked again instead of stopping.
  local tries=0
  while :; do
    printf '  %s→%s Every key above is yours? Type yes to trust them: ' "${UI_CYAN}" "${UI_R}"
    read -r k || { echo; k=""; }
    [ "$k" = "yes" ] && break
    tries=$((tries + 1))
    case "$k" in
      y|Y|Yes|YES|ye|Ye) [ "$tries" -lt 3 ] && { ui_warn "Type the whole word yes to trust these keys (anything else stops here)."; continue; } ;;
    esac
    rm -rf "$tmp"
    die "not confirmed; known-keys.txt not written. If a key above is not yours, remove it at https://github.com/settings/keys (and revoke tokens at https://github.com/settings/applications), then run this step again"
  done
  mkdir -p "$STATE"
  ( umask 077
    { sed 's/$/ github-auth/' "$tmp/auth.keys"; sed 's/$/ signing/' "$tmp/sign.keys"; } | atomic_write "$kk" ) \
    || { rm -rf "$tmp"; die "cannot write known-keys.txt"; }
  chmod 600 "$kk"
  rm -rf "$tmp"
  ui_ok "known-keys.txt written"
}

# render <template> <out> <label>: fill the launchd template. The @PROFILE@ line becomes the GITZILLA_PROFILE
# environment entry in a profile and is dropped for personal (so a personal plist is what it was before profiles).
render() {
  local prof='/@PROFILE@/d'
  [ -z "$GITZILLA_PROFILE" ] || prof="s|@PROFILE@|<key>GITZILLA_PROFILE</key><string>$GITZILLA_PROFILE</string>|"
  sed -e "$prof" -e "s|@LABEL@|$3|g" -e "s|@GITZILLA_HOME@|$GITZILLA_HOME|g" -e "s|@STATE@|$STATE|g" \
      -e "s|@CONFIG@|$GITZILLA_CONFIG_DIR|g" "$1" > "$2"
}

step_launchd() {
  local dir="$HOME/Library/LaunchAgents" job label plist uid out n jobs="agent reconcile rotate" alog="$STATE/log/agent.out" before
  protected_dir_check
  config_home_sync
  case "$GITZILLA_HOME$STATE$GITZILLA_CONFIG_DIR" in *\&*|*\|*|*\<*|*\>*|*\\*) die "unsupported characters in install paths" ;; esac
  mkdir -p "$dir" "$STATE/log" || die "cannot create $dir"
  uid="$(id -u)"
  before="$(wc -l < "$alog" 2>/dev/null | tr -d ' ')"; case "$before" in ''|*[!0-9]*) before=0 ;; esac
  if [ -n "$GITZILLA_PROFILE" ]; then
    # rotation belongs to the personal profile: no rotate job here, and one an earlier install loaded is removed
    jobs="agent reconcile"; label="$LABEL_PREFIX.rotate"
    "$LAUNCHCTL" bootout "gui/$uid/$label" >/dev/null 2>&1 || true
    rm -f "$dir/$label.plist"
  fi
  for job in $jobs; do
    label="$LABEL_PREFIX.$job"; plist="$dir/$label.plist"
    render "$here/launchd/$job.plist.tmpl" "$plist" "$label" || die "cannot render $job"
    plutil -lint "$plist" >/dev/null || die "rendered $plist is not a valid plist"
    out="$("$LAUNCHCTL" bootout "gui/$uid/$label" 2>&1)" || {
      case "$out" in
        *"not find"*|*"No such"*|*"not loaded"*|*"Could not find"*|*"not found"*|"") ;;
        *) say "note: bootout $label: $out" ;;
      esac
    }
    # bootout is asynchronous: wait (at most ~5 s) until the label is gone before bootstrapping
    n=0
    while "$LAUNCHCTL" print "gui/$uid/$label" >/dev/null 2>&1 && [ "$n" -lt 20 ]; do sleep "$LPOLL"; n=$((n + 1)); done
    "$LAUNCHCTL" bootstrap "gui/$uid" "$plist" || {
      sleep "$LRETRY"
      "$LAUNCHCTL" bootstrap "gui/$uid" "$plist" || die "launchctl bootstrap failed for $label"
    }
  done
  # The agent job runs once when it is loaded. A job that macOS does not let read the install folder fails at once with
  # "Operation not permitted" in its log (a clone in a protected folder that the path check above did not recognise).
  n=0
  while [ "$n" -lt 8 ]; do
    if tail -n +"$((before + 1))" "$alog" 2>/dev/null | grep -q 'Operation not permitted'; then
      RESUME_STEP=hook
      die "macOS does not let the background jobs read $GITZILLA_HOME (\"Operation not permitted\" in $alog), so no scheduled check can run. Move the gitzilla folder to a place outside Documents, Desktop, Downloads and cloud-synced folders (for example ~/gitzilla), cd there"
    fi
    sleep "$LPOLL"; n=$((n + 1))
  done
  if [ -n "$GITZILLA_PROFILE" ]; then
    ui_ok "launchd jobs loaded: agent (5 min), reconcile (hourly); no rotate job in a profile"
  else
    ui_ok "launchd jobs loaded: agent (5 min), reconcile (hourly), rotate (daily 10:00)"
  fi
}

step_first_rotation() {
  if [ -n "$GITZILLA_PROFILE" ]; then
    ui_note "first-rotation skipped in profile $GITZILLA_PROFILE: rotation belongs to the personal profile"
    return 0
  fi
  require_config
  ui_text "Your gh login is replaced by a fine-grained token that can read your repositories but cannot push, and that"
  ui_text "expires after 7 days. From now on gitzilla reminds you every $(wd_rotate_days gh) days to replace it."
  "$ROTATE" gh || die "rotate gh did not finish"
  ssh_clock_start
}

# ssh_clock_start: the SSH key was checked by this install, so its rotation interval counts from today. Without this a
# fresh install has no `last` for ssh and the daily check asks for a key rotation the very next morning. Only when ssh
# has no `last` and no rotation in progress; "start":"install" lets bin/status say where the date comes from
# (bin/rotate drops it at the first real rotation).
ssh_clock_start() {
  local rj="$STATE/rotation.json" cur='{}'
  if [ -s "$rj" ] && jq -e 'type == "object"' "$rj" >/dev/null 2>&1; then cur="$(cat "$rj")"; fi
  printf '%s' "$cur" | jq -e '((.ssh.last // 0) == 0) and ((.ssh.step // null) == null)' >/dev/null 2>&1 || return 0
  printf '%s' "$cur" | jq --argjson n "$(date +%s)" '.ssh = ((.ssh // {}) + {last: $n, step: null, start: "install"})' \
    | atomic_write "$rj" || { ui_warn "could not start the SSH key's rotation clock ($rj); gitzilla will ask for an SSH rotation tomorrow"; return 0; }
  ui_note "SSH key: its rotation interval counts from today (next reminder in $(wd_rotate_days ssh) days)."
}

# wait_event <base> <sha> <message>: poll /queue under a spinner until the Worker has classified the push of <sha>
# (QLEVEL set: silent, warning or critical; QFLAGS its flags) or POLL_TIMEOUT has passed. The Worker waits 20 s for a
# late note before it classifies a push. Returns 1 when the push never showed up.
wait_event() {
  local waited=0
  ui_spin_start "$3"
  while :; do
    queue_scan "$1" "$2" && [ -n "$QLEVEL" ] && break
    [ "$waited" -ge "$POLL_TIMEOUT" ] && break
    sleep "$POLL_INTERVAL"; waited=$((waited + POLL_INTERVAL))
  done
  ui_spin_stop
  [ -n "$QLEVEL" ]
}

# step_self_test: three rows, each recorded in install-selftest.log (rowN pass | FAIL | skipped).
#   1  a normal push (the hook sends its note) stays silent
#   2  a push without a note (--no-verify) raises an orange alert that reaches the phone
#   3  a test alert reaches every channel
# In a personal install the installer makes the two pushes itself (drill_push) and reads what the Worker decided from
# /queue, so the only questions left are about the phone. The person pushes by hand instead in an org or any other
# profile (the note must come from a Mac that joined the org), with GITZILLA_DRILL_PUSH=manual, and whenever a push or
# the queue fails. A failed row does not stop the install: SELFTEST_BAD=1 makes the closing summary say so.
SELFTEST_BAD=0
step_self_test() {
  mkdir -p "$STATE"
  local log="$STATE/install-selftest.log" bad=0 auto=0 base=0 done1=0 done2=0
  local repo="${OWNER:+$OWNER/}${DRILL_REPO:-$DRILL_DEFAULT}"
  DRILL_REPO="${DRILL_REPO:-$DRILL_DEFAULT}"
  ui_text "Three tests on your drill repo $repo (never a real repo)."
  if [ "$ORG_MODE" = 0 ] && [ -z "$GITZILLA_PROFILE" ] && [ "${GITZILLA_DRILL_PUSH:-auto}" = auto ] \
     && [ -n "${GITZILLA_URL:-}" ] && [ -n "${OWNER:-}" ]; then
    if queue_scan 0; then
      auto=1; base="$QMAX"
    else
      ui_warn "cannot read the Worker queue ($GITZILLA_URL/queue), so the installer cannot check the pushes itself:"
      ui_text "you make them by hand below. (Is Secretive running? Is the Worker deployed?)"
    fi
  fi
  if [ "$ORG_MODE" = 1 ]; then
    ui_note "(org: push from a Mac that joined the org with ./install.sh --join-org and whose key you approved, e.g. yours)"
  fi

  say ""
  ui_text "${UI_B}Test 1 of 3${UI_R} · a normal push stays silent"
  if [ "$auto" = 1 ]; then
    ui_spin_start "pushing a test commit the normal way (Touch ID may ask, for SSH and for signing)"
    if drill_push note; then
      done1=1
      ui_ok "pushed ${DRILL_SHA:0:7} to $repo; the hook sent its push note"
      if wait_event "$base" "$DRILL_SHA" "waiting for the Worker to match the push with its note (about 20 s)"; then
        if [ "$QLEVEL" = silent ]; then
          ui_ok "the Worker matched the push with your note: no alert"
          echo "row1 pass" >> "$log"
        else
          ui_err "the Worker raised an alert for this push (${QFLAGS:-$QLEVEL}): the push note did not reach it"
          ui_text "Push again in any of your repos and look for a line starting with \"gitzilla:\"; it says why." >&2
          echo "row1 FAIL" >> "$log"; bad=1
        fi
      else
        ui_err "GitHub did not report the push to the Worker within ${POLL_TIMEOUT}s (the github-app step checks that path)"
        echo "row1 FAIL" >> "$log"; bad=1
      fi
    else
      ui_warn "the installer could not push a test commit itself ($DRILL_ERR)"
    fi
  fi
  if [ "$done1" = 0 ]; then
    ui_todo "Row 1: make a SIGNED commit in $repo and push it normally."
    if ask_yes "Row 1 result: did it stay silent (no alert within 2 minutes)?"; then
      echo "row1 pass" >> "$log"
    else
      echo "row1 FAIL" >> "$log"; bad=1
    fi
  fi

  say ""
  ui_text "${UI_B}Test 2 of 3${UI_R} · a push without a note raises an alert"
  if [ "$auto" = 1 ] && [ "$done1" = 1 ]; then
    ui_spin_start "pushing a test commit without a note (git push --no-verify)"
    if drill_push nonote; then
      done2=1
      ui_ok "pushed ${DRILL_SHA:0:7} to $repo without a note"
      if wait_event "$base" "$DRILL_SHA" "waiting for the Worker to raise the alert (about 20 s)"; then
        case "$QLEVEL" in
          warning|critical)
            ui_ok "the Worker raised the alert (${QFLAGS:-$QLEVEL}) and sent it to your channels"
            if ask_yes "Row 2 result: did an orange (🟠) alert reach your phone?"; then
              echo "row2 pass" >> "$log"
            else
              ui_text "Check that the ntfy app on the phone is subscribed to the NTFY_TOPIC from the worker step."
              echo "row2 FAIL" >> "$log"; bad=1
            fi ;;
          *)
            ui_err "the Worker did not alert for a push that had no note (it reports: ${QLEVEL})"
            echo "row2 FAIL" >> "$log"; bad=1 ;;
        esac
      else
        ui_err "GitHub did not report the push to the Worker within ${POLL_TIMEOUT}s (the github-app step checks that path)"
        echo "row2 FAIL" >> "$log"; bad=1
      fi
    else
      ui_warn "the installer could not push a test commit itself ($DRILL_ERR)"
    fi
  fi
  if [ "$done2" = 0 ]; then
    ui_todo "Row 2: make a commit in $repo and push it with  git push --no-verify  (skips the hook, so no note is sent)."
    if ask_yes "Row 2 result: did an orange (🟠) alert reach your phone within 30 seconds?"; then
      echo "row2 pass" >> "$log"
    else
      echo "row2 FAIL" >> "$log"; bad=1
    fi
  fi

  say ""
  ui_text "${UI_B}Test 3 of 3${UI_R} · every channel gets a test alert"
  if ask_yes "Row 3: send a test alert to every channel now (rings the phone if calls are set up)?" y; then
    if ui_run "sending the test alert" "$NOTIFY_TEST"; then
      ui_ok "${UI_OUT:-test alert sent}"
      if ask_yes "Row 3 result: did every channel you set up (ntfy, Slack, the call) receive the test alert?"; then
        echo "row3 pass" >> "$log"
      else
        echo "row3 FAIL" >> "$log"; bad=1
      fi
    else
      ui_err "${UI_OUT:-the test alert could not be sent}"
      echo "row3 FAIL" >> "$log"; bad=1
    fi
  else
    ui_note "Row 3 skipped (send one any time with bin/notify-test)."
    echo "row3 skipped" >> "$log"
  fi
  say ""
  if [ "$bad" -eq 0 ]; then
    ui_ok "self-test passed"
  else
    SELFTEST_BAD=1
    ui_warn "self-test: a row failed (recorded in $log); investigate before relying on the watchdog"
  fi
  return 0
}

# ---------------------------------------------------------------------------------------------------------------
# --join-org <worker-url>: this Mac's developer joins an organization's gitzilla. Personal profile only; needs the
# personal config (OWNER) and push-note key. Reads the org login from <url>/health (which must report mode "org"),
# asks the org Worker to enroll the push-note key under OWNER (POST /enroll, signed by that key in namespace
# gitzilla-enroll; an admin approves it with bin/org approve), then records "<org>=<url>" in ORG_WORKERS so that
# bin/note sends notes for that org's repos to that Worker. Rerunning is safe: the same org and URL only re-posts
# /enroll (202 pending / 409 already a member); a new URL for a joined org asks first (default no).
JOIN_USAGE="usage: install.sh --join-org <https-worker-url>"
join_org() {
  local url="${1%/}" login pubfile pub fp health mode org cur dir code err new pair rfp other="" pairs=()
  [ -z "$GITZILLA_PROFILE" ] || die "--join-org runs in the personal profile only (it records the org in the personal config, which the pre-push hook reads); run it without GITZILLA_PROFILE. Nothing changed."
  wd_valid_worker_url "$url" || die "--join-org needs the org Worker's https URL with no path (e.g. https://gitzilla-acme.example.workers.dev). Nothing changed."
  [ -n "${OWNER:-}" ] && [ -n "${GITZILLA_URL:-}" ] || die "no personal config ($GITZILLA_CONFIG_DIR/config): install gitzilla for your own account first (./install.sh), then join the org. Nothing changed."
  login="$(wd_lc "$OWNER")"
  [[ $login =~ $WD_LOGIN_RE ]] || die "OWNER '$OWNER' in $GITZILLA_CONFIG_DIR/config is not a GitHub login. Nothing changed."
  pubfile="${NOTE_PUBKEY_FILE:-$PUBFILE}"
  pub="$(head -n1 "$pubfile" 2>/dev/null | awk '{print $1" "$2}')"
  case "$pub" in "ecdsa-sha2-nistp256 "?*) ;; *) die "the push-note key ($pubfile) is missing or not an ecdsa-sha2-nistp256 (Secretive) key; run ./install.sh --from-step note-key. Nothing changed." ;; esac
  fp="$(printf '%s\n' "$pub" | ssh-keygen -lf - 2>/dev/null | awk '{print $2}')"
  [[ $fp =~ $WD_FP_RE ]] || die "ssh-keygen cannot read the push-note key ($pubfile). Nothing changed."

  ui_spin_start "asking $url which organization it watches"
  health="$("$CURL" --max-time 10 -sS -f "$url/health" </dev/null 2>/dev/null)" || die "cannot reach $url/health; check the URL your admin gave you. Nothing changed."
  ui_spin_stop
  mode="$(printf '%s' "$health" | jq -r '.mode // empty' 2>/dev/null)"
  org="$(printf '%s' "$health" | jq -r '.org // empty' 2>/dev/null)"
  [ "$mode" = org ] || die "$url is not an organization's gitzilla Worker (its /health does not report mode \"org\"). Nothing changed."
  org="$(wd_lc "$org")"
  [[ $org =~ $WD_LOGIN_RE ]] || die "$url does not name its organization (/health has no valid org login; the admin must set ORG). Nothing changed."
  [ "$org" != "$login" ] || die "$url watches $org, which is your own account (the personal Worker covers it). Nothing changed."

  # split without globbing: a hand-edited entry with * or ? must not expand to file names
  IFS=$' \t\n' read -r -d '' -a pairs <<< "${ORG_WORKERS:-}" || true
  cur="$(wd_org_worker "$org")"
  if [ -n "$cur" ] && [ "$cur" != "$url" ]; then
    ui_warn "You already joined $org with the Worker $cur."
    ask_yes "Replace it with $url?" || die "kept $org=$cur. Nothing changed."
  fi
  if [ "$cur" != "$url" ]; then
    # the same URL already recorded for another org: its /health now names $org (its ORG changed, or it is not who
    # you think). Adding a second mapping would send $org's push notes there, so ask first.
    for pair in ${pairs[@]+"${pairs[@]}"}; do
      [ "${pair#*=}" = "$url" ] && [ "$(wd_lc "${pair%%=*}")" != "$org" ] && other="${other:+$other, }${pair%%=*}"
    done
    if [ -n "$other" ]; then
      ui_warn "The Worker $url is already recorded for: $other. It now says it watches $org's repos."
      ask_yes "This Worker watches $org's repos. Join $org with it as well?" || die "$org not joined. Nothing changed."
    fi
  fi

  dir="$(mktemp -d)" || die "mktemp failed"
  jq -cn --arg l "$login" --arg k "$pub" --argjson ts "$(date +%s)" --arg n "$(openssl rand -hex 16)" \
    '{login:$l,pubkey:$k,ts:$ts,nonce:$n}' | tr -d '\n' > "$dir/payload"
  [ -s "$dir/payload" ] || { rm -rf "$dir"; die "cannot build the enrollment request. Nothing changed."; }
  wd_envelope gitzilla-enroll "$dir/payload" "$dir/body" || { rm -rf "$dir"; die "enrollment request: $WD_REASON (is Secretive running?). Nothing changed."; }
  ui_spin_start "sending your enrollment request to the $org Worker"
  code="$("$CURL" --max-time 15 -sS -o "$dir/resp" -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
          --data-binary @"$dir/body" "$url/enroll" </dev/null 2>/dev/null)"
  ui_spin_stop
  err="$(jq -r '.error // empty' "$dir/resp" 2>/dev/null | tr -cd 'A-Za-z0-9 ._:/()-' | cut -c1-200)"
  rfp="$(jq -r '.fingerprint // empty' "$dir/resp" 2>/dev/null | tr -cd 'A-Za-z0-9+/:=' | cut -c1-100)"
  rm -rf "$dir"
  case "$code" in
    202) ui_ok "enrollment requested: $login is pending approval by a $org gitzilla admin"
         if [ "$rfp" != "$fp" ]; then
           echo
           ui_warn "WARNING: FINGERPRINT MISMATCH. The $org Worker recorded ${rfp:-no fingerprint}, but your push-note key is $fp."
           ui_text "Something between this Mac and the Worker changed the request, or the Worker is not what it claims."
           ui_text "Do not ask your admin to approve anything; tell them about this mismatch instead."
           echo
           wd_log "install: join $org: fingerprint mismatch (Worker: ${rfp:-none})"
         fi ;;
    409) ui_ok "already a member of $org's gitzilla with this key (nothing to approve)" ;;
    ""|000) die "cannot reach $url/enroll. Nothing changed." ;;
    *) die "the $org Worker refused the enrollment: ${err:-HTTP $code} (HTTP $code). Nothing changed." ;;
  esac

  if [ "$cur" != "$url" ]; then
    new=""
    for pair in ${pairs[@]+"${pairs[@]}"}; do [ "$(wd_lc "${pair%%=*}")" = "$org" ] || new="${new:+$new }$pair"; done
    new="${new:+$new }$org=$url"
    ( umask 077
      { grep -v '^ORG_WORKERS=' "$GITZILLA_CONFIG_DIR/config"; printf 'ORG_WORKERS=%q\n' "$new"; } \
        | atomic_write "$GITZILLA_CONFIG_DIR/config" ) || die "cannot write $GITZILLA_CONFIG_DIR/config"
    chmod 600 "$GITZILLA_CONFIG_DIR/config"
    ORG_WORKERS="$new"
    wd_log "install: joined org $org ($url)"
    ui_ok "push notes for $org/* repos now go to $url"
  else
    ui_ok "$org is already set up on this Mac ($url)"
  fi
  echo
  ui_todo "Tell your gitzilla admin this fingerprint: $fp"
  ui_text "Do it in person or over a channel you trust. They approve it with:"
  ui_cmd "bin/org approve $login $fp"
}

# relink_here (install.sh --relink): point the push hook, the LaunchAgents and the config at this folder. Runs the hook
# step (personal profile only) and the launchd step, and nothing else: no other step, no change to the install
# progress. A failure names --relink as the command to run again.
relink_here() {
  require_config
  [ -s "$STEPFILE" ] || die "gitzilla is not installed for this profile yet (no $STEPFILE); run the installer instead: $(resume_cmd prereqs | sed 's/ --from-step prereqs$//')"
  ui_title "Pointing gitzilla at $GITZILLA_HOME"
  RELINK=1
  if [ -z "$GITZILLA_PROFILE" ]; then CUR_STEP=hook; step_hook; fi
  CUR_STEP=launchd; step_launchd
  CUR_STEP=""
  echo
  ui_ok "The push hook, the background jobs and the config now use $GITZILLA_HOME."
  ui_note "Check with: ${GITZILLA_PROFILE:+GITZILLA_PROFILE=$GITZILLA_PROFILE }$(wd_cli status "$GITZILLA_HOME/bin/gitzilla status")"
}

# ---------------------------------------------------------------------------------------------------------------
from=""; join=""; join_set=0; relink=0
while [ $# -gt 0 ]; do
  case "$1" in
    --from-step) [ $# -ge 2 ] || { echo "$USAGE" >&2; exit 2; }; from="$2"; shift ;;
    --join-org) [ $# -ge 2 ] || { echo "$JOIN_USAGE" >&2; exit 2; }; join="$2"; join_set=1; shift ;;
    --org) shift ;; # read (and checked) before bin/lib.sh, above
    --relink) relink=1 ;;
    -h|--help) echo "$USAGE"; echo "steps: $STEPS"; exit 0 ;;
    *) echo "$USAGE" >&2; exit 2 ;;
  esac
  shift
done
if [ "$join_set" = 1 ]; then
  [ -z "$from" ] || { echo "install: --join-org and --from-step do not combine" >&2; exit 2; }
  [ "$org_set" = 0 ] || { echo "install: --join-org and --org do not combine (join from your personal gitzilla, without --org)" >&2; exit 2; }
  join_org "$join"
  exit 0
fi
if [ "$relink" = 1 ]; then
  [ -z "$from" ] || { echo "install: --relink and --from-step do not combine" >&2; exit 2; }
  relink_here
  exit 0
fi
if [ -n "$from" ]; then
  case " $STEPS " in *" $from "*) ;; *) echo "install: unknown step '$from'. Valid steps: $STEPS" >&2; exit 2 ;; esac
fi
mkdir -p "$STATE" || die "cannot create $STATE"

start="$from"
if [ -z "$start" ]; then
  last="$(cat "$STEPFILE" 2>/dev/null)"
  if [ -z "$last" ]; then
    start="prereqs"
  else
    case " $STEPS " in *" $last "*) ;; *) die "$STEPFILE holds an unknown step '$last'" ;; esac
    start=""; seen=0
    for s in $STEPS; do
      if [ "$seen" = 1 ]; then start="$s"; break; fi
      [ "$s" = "$last" ] && seen=1
    done
    if [ -z "$start" ]; then
      ui_ok "gitzilla is already installed (last step: $last)."
      ui_note "To rerun one step and everything after it:  $(resume_cmd '<name>')"
      ui_note "Steps: $STEPS"
      exit 0
    fi
  fi
fi

# intro: what is about to happen and what to have ready, once, on a fresh install.
intro() {
  local n; n="$(set -- $STEPS; echo $#)"
  if [ "$ORG_MODE" = 1 ]; then
    ui_title "gitzilla · setup for the $ORG_LOGIN organization"
    ui_text "Tells the team within a minute when someone pushes to a $ORG_LOGIN repository"
    ui_text "without a push note from an approved member's Mac."
    say ""
    ui_text "$n steps, about 20 minutes. You can stop at any time: the same command continues"
    ui_text "where you left off."
    say ""
    ui_text "Have these ready:"
    ui_text "  • owner rights in $ORG_LOGIN (to create its GitHub App and a read-only token)"
    ui_text "  • a Cloudflare account (free): the alert service runs there"
    ui_text "  • your own gitzilla already installed on this Mac (its push-note key becomes the admin key)"
    ui_text "  • the ntfy app on the phones that should get alerts (free)"
    ui_text "  • optional: a Slack incoming-webhook URL for the team channel"
    ui_text "  • optional: ntfy Pro with verified phone numbers and an access token, for calls"
  else
    ui_title "gitzilla · setup"
    ui_text "Tells you within a minute when someone pushes to your GitHub repositories"
    ui_text "from anywhere but this Mac."
    say ""
    ui_text "$n steps, about 20 minutes. You can stop at any time: ./install.sh continues"
    ui_text "where you left off."
    say ""
    ui_text "Have these ready:"
    ui_text "  • a Cloudflare account (free): the alert service runs there"
    ui_text "  • the ntfy app on your phone (free): alerts arrive there"
    ui_text "  • Secretive with your GitHub SSH key, and Touch ID"
    ui_text "  • optional: a Slack incoming-webhook URL"
    ui_text "  • optional: ntfy Pro with verified phone numbers and an access token, for calls"
  fi
}

# summary: what is installed and what happens next, after the last step.
summary() {
  local n=0
  [ -f "$STATE/repos.txt" ] && n="$(grep -c . "$STATE/repos.txt" 2>/dev/null)"
  if [ "$SELFTEST_BAD" = 1 ]; then
    ui_title "gitzilla is installed, but its self-test failed"
    ui_warn "install finished. Do not rely on the alerts yet: fix what the self-test reported, then run it again:"
    ui_cmd "$(resume_cmd self-test)"
  else
    ui_title "gitzilla is installed"
    ui_ok "install finished."
  fi
  ui_text "Alerts     ${GITZILLA_URL:-your Worker} → your phone (ntfy), plus Slack and calls if you set them up"
  if [ "$n" = 1 ]; then ui_text "Watching   1 repository of ${OWNER:-your account}"
  else ui_text "Watching   $n repositories of ${OWNER:-your account}"; fi
  if [ -n "$GITZILLA_PROFILE" ]; then
    ui_text "Checks     every 5 minutes (agent) and hourly (reconcile), while this Mac is awake"
  else
    ui_text "Checks     every 5 minutes (agent), hourly (reconcile), daily at 10:00 (rotate), while this Mac is awake"
    ui_text "Rotation   reminders to replace the gh token every $(wd_rotate_days gh) days and the SSH key every $(wd_rotate_days ssh) days"
  fi
  say ""
  ui_text "Useful commands:"
  ui_cmd "${GITZILLA_PROFILE:+GITZILLA_PROFILE=$GITZILLA_PROFILE }$(wd_cli status 'bin/gitzilla status')"
  ui_note "  check that everything is still working (changes nothing)"
  ui_cmd "${GITZILLA_PROFILE:+GITZILLA_PROFILE=$GITZILLA_PROFILE }$(wd_cli test-alert bin/notify-test)"
  ui_note "  send a test alert to every channel"
  ui_cmd "$(resume_cmd '<name>')"
  ui_note "  rerun one step and everything after it"
  ui_note "The full drill is in tests/drill.md; to remove gitzilla see README, \"Uninstall\"."
}

[ -n "$from" ] || [ -n "${last:-}" ] || intro
total="$(set -- $STEPS; echo $#)"
go=0; finished=0
for s in $STEPS; do
  [ "$s" = "$start" ] && go=1
  [ "$go" = 1 ] || continue
  CUR_STEP="$s"; RESUME_STEP=""
  ui_step "$(step_index "$s")" "$total" "$s" "$(step_why "$s")"
  "step_${s//-/_}" || die "step $s failed"
  printf '%s\n' "$s" | atomic_write "$STEPFILE" || die "cannot record progress"
  wd_log "install: step $s done"
  [ "$s" = "${STEPS##* }" ] && finished=1
  [ "$s" = "${GITZILLA_INSTALL_STOP_AFTER:-}" ] && break
done
CUR_STEP=""
if [ "$finished" = 1 ]; then
  summary
else
  say ""
  ui_ok "install finished. (stopped after the $s step: GITZILLA_INSTALL_STOP_AFTER)"
fi
if [ "$ORG_MODE" = 1 ]; then
  # restore sends its note to the org Worker's /note, which accepts member keys only (not the admin key as such)
  say ""
  ui_warn "IMPORTANT: join your own organization and approve your own key, or restore cannot send its note and skips every"
  ui_text "ref with \"could not send note (worker returned 401)\":"
  ui_cmd "./install.sh --join-org ${GITZILLA_URL:-<org-worker-url>}      (personal gitzilla, no GITZILLA_PROFILE)"
  ui_cmd "GITZILLA_PROFILE=$GITZILLA_PROFILE bin/org approve <your-login> <the fingerprint --join-org printed>"
fi
