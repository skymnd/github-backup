#!/usr/bin/env bash
#
# Test suite for scripts/backup.sh. Needs bash, git, jq and gitleaks.
# Everything runs offline: Gitea and GitHub are stubbed and "GitHub" git
# remotes are local bare repositories.
#
# Usage: tests/run.sh

set -uo pipefail

TESTS_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$TESTS_DIR/../scripts/backup.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0

pass() { PASS=$((PASS + 1)); printf '  ok   %s\n' "$1"; }
fail() { FAIL=$((FAIL + 1)); printf '  FAIL %s\n' "$1"; }

assert_eq() { # name expected actual
  if [[ $2 == "$3" ]]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; fi
}
assert_contains() { # name haystack needle
  if [[ $2 == *"$3"* ]]; then pass "$1"; else fail "$1 (missing '$3')"; fi
}
assert_not_contains() { # name haystack needle
  if [[ $2 != *"$3"* ]]; then pass "$1"; else fail "$1 (found '$3')"; fi
}

# Git helpers ---------------------------------------------------------------

git_q() { git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false "$@"; }

# make_repo DIR: a repo with one commit on main and a tag.
make_repo() {
  local dir=$1
  git_q init -q -b main "$dir"
  echo "hello" >"$dir/README.md"
  git_q -C "$dir" add -A
  git_q -C "$dir" commit -q -m init
  git_q -C "$dir" tag v1
  # A pull request ref like the ones Gitea creates; must never be pushed.
  git_q -C "$dir" update-ref refs/pull/1/head HEAD
}

fake_token() { printf 'ghp_%s' "$(head -c 400 /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 36)"; }

# Script under test ---------------------------------------------------------

# shellcheck source=../scripts/backup.sh
source "$SCRIPT"
set +e +u
trap 'rm -rf "$TMP"' EXIT # sourcing replaces nothing, but be explicit

export HOMELAB_DOMAIN="mylab.example"
CLONE_RETRY_DELAY=0
CLONE_INTERVAL=0
export GITEA_URL="https://gitea.invalid"

# Run a command in a subshell with strict mode like the real script.
# Sets OUT and STATUS.
run() {
  OUT=$(
    set -euo pipefail
    "$@" 2>&1
  )
  STATUS=$?
}

new_workdir() {
  WORK_DIR="$TMP/work.$RANDOM"
  OWN_WORK_DIR=
  mkdir -p "$WORK_DIR"
  init_workdir
}

# ---------------------------------------------------------------------------
echo "Task 1: repo discovery"

PAGE1=$(jq -cn '[range(0;50) | {name: "r\(.)", clone_url: "u\(.)", private: false, empty: false, default_branch: "main"}]')
PAGE2='[{"name":"priv","clone_url":"x","private":true,"empty":false,"default_branch":"main"},
        {"name":"blank","clone_url":"x","private":false,"empty":true,"default_branch":"main"},
        {"name":"last","clone_url":"https://g/last.git","private":false,"empty":false,"default_branch":"master"}]'

gitea_get() {
  case $1 in
    *"/orgs/home/repos?page=1&limit=50") printf '%s' "$PAGE1" ;;
    *"/orgs/home/repos?page=2&limit=50") printf '%s' "$PAGE2" ;;
    *"/orgs/home/repos?page=3&limit=50") printf '[]' ;;
    *) echo "unexpected URL $1" >&2; return 1 ;;
  esac
}

GITEA_ORG=home
all=$(fetch_org_repos)
assert_eq "fetches every page" 53 "$(jq length <<<"$all")"
public=$(filter_public_repos <<<"$all")
assert_eq "skips private and empty repos" 51 "$(wc -l <<<"$public" | tr -d ' ')"
assert_not_contains "private repo is not listed" "$public" "priv"
assert_not_contains "empty repo is not listed" "$public" "blank"
assert_contains "lists name, url and default branch" "$public" $'last\thttps://g/last.git\tmaster'

gitea_get() { printf '{"message":"not found"}'; }
run fetch_org_repos
assert_eq "non-array API response fails" 1 "$STATUS"

valid_repo_name "my-repo_1.x" && pass "accepts normal repo name" || fail "accepts normal repo name"
valid_repo_name ".." && fail "rejects .." || pass "rejects .."
valid_repo_name "a/b" && fail "rejects slash" || pass "rejects slash"

# ---------------------------------------------------------------------------
echo "Task 2: mirror clone and secret scan"

new_workdir
build_gitleaks_config "$WORK_DIR/gitleaks.toml"
assert_contains "config extends default rules" "$(cat "$WORK_DIR/gitleaks.toml")" "useDefault = true"
assert_contains "config has domain rule" "$(cat "$WORK_DIR/gitleaks.toml")" 'mylab\.example'

# A clone that keeps failing is retried, then reported as failed.
run mirror_clone nothing "$TMP/does-not-exist"
assert_eq "failing clone returns an error" 1 "$STATUS"
assert_contains "failing clone is retried" "$OUT" "clone attempt 3 of 4 failed"

# Clean repo.
make_repo "$TMP/clean"
mirror_clone clean "$TMP/clean"
run scan_repo clean
assert_eq "clean repo passes" 0 "$STATUS"
[[ -d $WORK_DIR/mirrors/clean.git/refs ]] && pass "mirror clone created" || fail "mirror clone created"

# Secret committed and then deleted: only history still has it.
make_repo "$TMP/leaky"
TOKEN=$(fake_token)
echo "GITHUB_TOKEN=$TOKEN" >"$TMP/leaky/.env"
git_q -C "$TMP/leaky" add -A
git_q -C "$TMP/leaky" commit -q -m "add env"
git_q -C "$TMP/leaky" rm -q .env
git_q -C "$TMP/leaky" commit -q -m "remove env"
mirror_clone leaky "$TMP/leaky"
run scan_repo leaky
assert_eq "secret deleted in history is found" 2 "$STATUS"
assert_contains "finding names the repo" "$OUT" "leaky:"
assert_contains "finding names the file" "$OUT" ".env"
assert_not_contains "secret value is not printed" "$OUT" "$TOKEN"
assert_contains "output includes the ignore fingerprint" "$OUT" "ignore with: "
assert_not_contains "secret value not in stderr log" "$(cat "$WORK_DIR/reports/leaky.err")" "$TOKEN"

# Domain and IP rules.
make_repo "$TMP/domain"
echo "host: gitea.mylab.example" >"$TMP/domain/config.yml"
git_q -C "$TMP/domain" add -A && git_q -C "$TMP/domain" commit -q -m cfg
mirror_clone domain "$TMP/domain"
run scan_repo domain
assert_eq "homelab domain is found" 2 "$STATUS"
assert_contains "domain rule id reported" "$OUT" "homelab-domain"

make_repo "$TMP/ip"
# The IPs are assembled at runtime so this repo (which is itself backed up
# and scanned) never contains a literal internal IP.
ip_parts=("10" "0.0.5" "192" "168.1.20" "172" "16.4.4" "172" "31.255.1")
for ((n = 0; n < ${#ip_parts[@]}; n += 2)); do
  ip="${ip_parts[n]}.${ip_parts[n + 1]}"
  echo "ip: $ip" >"$TMP/ip/f.txt"
  git_q -C "$TMP/ip" add -A && git_q -C "$TMP/ip" commit -q -m "ip $ip"
done
mirror_clone ip "$TMP/ip"
run scan_repo ip
assert_eq "internal IPs are found" 2 "$STATUS"
assert_contains "ip rule id reported" "$OUT" "internal-ip"
assert_eq "all four IPs reported" 4 "$(grep -c 'internal-ip in' <<<"$OUT")"

make_repo "$TMP/placeholder"
printf 'IP=X.X.X.X\nDOMAIN=domain.tld\nPUBLIC=8.8.8.8\nOTHER=172.32.0.1\n' >"$TMP/placeholder/.env.template"
git_q -C "$TMP/placeholder" add -A && git_q -C "$TMP/placeholder" commit -q -m tmpl
mirror_clone placeholder "$TMP/placeholder"
run scan_repo placeholder
assert_eq "placeholders and public IPs pass" 0 "$STATUS"

# Secrets that exist only on a pull request ref are not published, so they do not block.
make_repo "$TMP/prref"
git_q -C "$TMP/prref" checkout -q -b pr
echo "GITHUB_TOKEN=$(fake_token)" >"$TMP/prref/.env"
git_q -C "$TMP/prref" add -A && git_q -C "$TMP/prref" commit -q -m pr
git_q -C "$TMP/prref" update-ref refs/pull/2/head HEAD
git_q -C "$TMP/prref" checkout -q main && git_q -C "$TMP/prref" branch -q -D pr
mirror_clone prref "$TMP/prref"
run scan_repo prref
assert_eq "refs/pull content is not scanned" 0 "$STATUS"

# A secret on a non-default branch is found.
make_repo "$TMP/branchy"
git_q -C "$TMP/branchy" checkout -q -b feature
echo "GITHUB_TOKEN=$(fake_token)" >"$TMP/branchy/.env"
git_q -C "$TMP/branchy" add -A && git_q -C "$TMP/branchy" commit -q -m feat
git_q -C "$TMP/branchy" checkout -q main
mirror_clone branchy "$TMP/branchy"
run scan_repo branchy
assert_eq "secret on another branch is found" 2 "$STATUS"

# .gitleaksignore suppresses a reviewed finding.
fingerprint=$(jq -r '.[0] | "\(.Commit):\(.File):\(.RuleID):\(.StartLine)"' "$WORK_DIR/reports/branchy.json")
printf '%s\n' "$fingerprint" >"$TMP/ignore"
GITLEAKS_IGNORE_PATH="$TMP/ignore" run scan_repo branchy
assert_eq ".gitleaksignore fingerprint is honoured" 0 "$STATUS"

# Gmail addresses. Built at runtime so this repo never contains one.
GMAIL_ADDR="someone.test@$(printf 'g%s' mail).com"

make_repo "$TMP/gmail-content"
echo "contact: $GMAIL_ADDR" >"$TMP/gmail-content/README.md"
git_q -C "$TMP/gmail-content" add -A && git_q -C "$TMP/gmail-content" commit -q -m contact
mirror_clone gmail-content "$TMP/gmail-content"
run scan_repo gmail-content
assert_eq "Gmail address in file content is found" 2 "$STATUS"
assert_contains "gmail rule id reported" "$OUT" "gmail-address"
assert_not_contains "Gmail address not printed (content)" "$OUT" "$GMAIL_ADDR"

make_repo "$TMP/gmail-author"
echo change >>"$TMP/gmail-author/README.md"
git -c user.name=t -c user.email="$GMAIL_ADDR" -c commit.gpgsign=false -C "$TMP/gmail-author" commit -qam "by gmail"
mirror_clone gmail-author "$TMP/gmail-author"
run check_commit_emails gmail-author
assert_eq "Gmail author email is found" 2 "$STATUS"
assert_contains "names author and committer" "$OUT" "Gmail author and committer email in commit"
assert_not_contains "Gmail address not printed (metadata)" "$OUT" "$GMAIL_ADDR"
run scan_repo gmail-author
assert_eq "gitleaks alone misses the author email" 0 "$STATUS"

make_repo "$TMP/gmail-committer"
echo change >>"$TMP/gmail-committer/README.md"
git_q -C "$TMP/gmail-committer" add -A
GIT_COMMITTER_EMAIL="$GMAIL_ADDR" git_q -C "$TMP/gmail-committer" commit -q -m "web merge"
mirror_clone gmail-committer "$TMP/gmail-committer"
run check_commit_emails gmail-committer
assert_eq "Gmail committer email is found" 2 "$STATUS"
assert_contains "names committer only" "$OUT" "Gmail committer email in commit"

run check_commit_emails clean
assert_eq "noreply emails pass" 0 "$STATUS"

# Gmail email only on a pull request ref is never published, so it passes.
make_repo "$TMP/gmail-pr"
git_q -C "$TMP/gmail-pr" checkout -q -b pr
echo pr >"$TMP/gmail-pr/pr.txt" && git_q -C "$TMP/gmail-pr" add -A
GIT_AUTHOR_EMAIL="$GMAIL_ADDR" git_q -C "$TMP/gmail-pr" commit -q -m pr
git_q -C "$TMP/gmail-pr" update-ref refs/pull/3/head HEAD
git_q -C "$TMP/gmail-pr" checkout -q main && git_q -C "$TMP/gmail-pr" branch -q -D pr
mirror_clone gmail-pr "$TMP/gmail-pr"
run check_commit_emails gmail-pr
assert_eq "Gmail email on refs/pull only passes" 0 "$STATUS"

# Config validation.
HOMELAB_DOMAIN="" run build_gitleaks_config "$TMP/x.toml"
assert_eq "empty HOMELAB_DOMAIN fails" 1 "$STATUS"
HOMELAB_DOMAIN="bad domain'" run build_gitleaks_config "$TMP/x.toml"
assert_eq "invalid HOMELAB_DOMAIN fails" 1 "$STATUS"

# ---------------------------------------------------------------------------
echo "Task 3: GitHub create and push"

GH_USER=me
GH_BACKUP_TOKEN="tok_SENTINEL_$RANDOM"
GH_GIT_BASE="file://$TMP/github"
mkdir -p "$TMP/github/me"
API_LOG="$TMP/api.log"
: >"$API_LOG"

# Stub GitHub API backed by directories under $TMP/github/me.
github_api() {
  local method=$1 path=$2 data=${3:-}
  echo "$method $path $data" >>"$API_LOG"
  local name=${path##*/}
  case "$method $path" in
    "GET /repos/me/"*)
      if [[ -d $TMP/github/me/$name.git ]]; then
        printf '{"default_branch":"%s","private":%s}' "${STUB_DEFAULT:-main}" "${STUB_PRIVATE:-false}" >"$GH_BODY"
        echo 200
      else
        printf '{"message":"Not Found"}' >"$GH_BODY"
        echo 404
      fi
      ;;
    "POST /user/repos")
      n=$(jq -r .name <<<"$data")
      [[ $(jq -r .private <<<"$data") == false ]] || { echo 422; return; }
      git init -q --bare "$TMP/github/me/$n.git"
      printf '{"default_branch":"main"}' >"$GH_BODY"
      echo 201
      ;;
    "PATCH /repos/me/"*)
      echo 200
      ;;
    *) echo "unexpected $method $path" >&2; echo 500 ;;
  esac
}

new_workdir
make_repo "$TMP/app"
git_q -C "$TMP/app" checkout -q -b feature
echo x >"$TMP/app/f" && git_q -C "$TMP/app" add -A && git_q -C "$TMP/app" commit -q -m f
git_q -C "$TMP/app" checkout -q main
mirror_clone app "$TMP/app"

ensure_github_repo app
assert_eq "missing repo is created" created "$REPO_STATE"
assert_contains "repo created as public" "$(cat "$API_LOG")" '"private":false'
ensure_github_repo app
assert_eq "existing repo is not created again" exists "$REPO_STATE"
assert_eq "create called once" 1 "$(grep -c '^POST' "$API_LOG")"

run push_repo app
assert_eq "push succeeds" 0 "$STATUS"
refs=$(git -C "$TMP/github/me/app.git" for-each-ref --format='%(refname)')
assert_contains "branch pushed" "$refs" "refs/heads/main"
assert_contains "other branch pushed" "$refs" "refs/heads/feature"
assert_contains "tag pushed" "$refs" "refs/tags/v1"
assert_not_contains "pull request refs not pushed" "$refs" "refs/pull"
assert_not_contains "token not in push output" "$OUT" "$GH_BACKUP_TOKEN"

# Force and prune: rewrite history and delete a branch and tag in the source.
git_q -C "$TMP/app" branch -q -D feature
git_q -C "$TMP/app" tag -d v1 >/dev/null
git_q -C "$TMP/app" commit -q --amend -m "rewritten"
mirror_clone app "$TMP/app"
run push_repo app
assert_eq "force push after history rewrite succeeds" 0 "$STATUS"
assert_eq "GitHub matches rewritten history" "$(git -C "$TMP/app" rev-parse main)" "$(git -C "$TMP/github/me/app.git" rev-parse main)"
refs=$(git -C "$TMP/github/me/app.git" for-each-ref --format='%(refname)')
assert_not_contains "deleted branch is pruned" "$refs" "refs/heads/feature"
assert_not_contains "deleted tag is pruned" "$refs" "refs/tags/v1"

# Private existing repo: warn, do not change.
STUB_PRIVATE=true
WARNINGS=()
ensure_github_repo app
assert_contains "private GitHub repo triggers a warning" "${WARNINGS[*]}" "private"
STUB_PRIVATE=false

# Default branch sync.
: >"$API_LOG"
STUB_DEFAULT=main
GH_DEFAULT_BRANCH=main
sync_default_branch app main
assert_eq "no PATCH when default branch matches" "" "$(cat "$API_LOG")"
git_q -C "$TMP/app" branch -q dev
mirror_clone app "$TMP/app"
sync_default_branch app dev
assert_contains "PATCH when default branch differs" "$(cat "$API_LOG")" "PATCH /repos/me/app"
: >"$API_LOG"
sync_default_branch app missing
assert_eq "no PATCH for a branch that does not exist" "" "$(cat "$API_LOG")"

# ---------------------------------------------------------------------------
echo "End to end: main()"

# Build a fake Gitea org with 'good' and 'bad' repos.
setup_org() {
  rm -rf "$TMP/github" "$TMP/src"
  mkdir -p "$TMP/github/me" "$TMP/src"
  make_repo "$TMP/src/good"
  make_repo "$TMP/src/second"
  ORG_JSON=$(jq -cn --arg d "$TMP/src" '[
    {name:"good", clone_url:"\($d)/good", private:false, empty:false, default_branch:"main"},
    {name:"second", clone_url:"\($d)/second", private:false, empty:false, default_branch:"main"},
    {name:"hidden", clone_url:"\($d)/hidden", private:true, empty:false, default_branch:"main"}]')
}
gitea_get() {
  case $1 in
    *page=1*) printf '%s' "$ORG_JSON" ;;
    *) printf '[]' ;;
  esac
}
export GITEA_URL=https://gitea.invalid GITEA_ORG=home GH_USER=me
export GH_GIT_BASE="file://$TMP/github"

# GitHub listing for the unmanaged report.
EXTRA_GH_REPOS='[]'
github_api_base=$(declare -f github_api)
eval "${github_api_base/github_api ()/github_api_inner ()}"
github_api() {
  if [[ $1 == GET && $2 == /user/repos* ]]; then
    if [[ $2 == *page=1 ]]; then
      jq -cn --argjson extra "$EXTRA_GH_REPOS" '[{name:"good",fork:false,private:false}] + $extra' >"$GH_BODY"
    else
      echo '[]' >"$GH_BODY"
    fi
    echo 200
  else
    github_api_inner "$@"
  fi
}

# Happy path.
setup_org
WORK_DIR="" run main
assert_eq "clean run succeeds" 0 "$STATUS"
[[ -d $TMP/github/me/good.git && -d $TMP/github/me/second.git ]] && pass "public repos pushed" || fail "public repos pushed"
[[ ! -d $TMP/github/me/hidden.git ]] && pass "private repo not pushed" || fail "private repo not pushed"
assert_contains "summary lists created repos" "$OUT" "Created (2)"
assert_not_contains "token not in run output" "$OUT" "$GH_BACKUP_TOKEN"

# Second run updates instead of creating.
WORK_DIR="" run main
assert_contains "second run reports updates" "$OUT" "Updated (2)"

# One leaky repo blocks everything.
setup_org
echo "GITHUB_TOKEN=$(fake_token)" >"$TMP/src/second/.env"
git_q -C "$TMP/src/second" add -A && git_q -C "$TMP/src/second" commit -q -m leak
WORK_DIR="" run main
assert_eq "scan finding fails the run" 1 "$STATUS"
assert_contains "failure names the leaky repo" "$OUT" "second:"
assert_eq "nothing is pushed on a finding" 0 "$(find "$TMP/github/me" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')"

# A Gmail commit email blocks everything too.
setup_org
echo more >>"$TMP/src/second/README.md"
GIT_COMMITTER_EMAIL="someone.test@$(printf 'g%s' mail).com" git_q -C "$TMP/src/second" commit -qam merge
WORK_DIR="" run main
assert_eq "Gmail commit email fails the run" 1 "$STATUS"
assert_contains "email failure names the repo" "$OUT" "second: Gmail committer email"
assert_eq "nothing is pushed on a Gmail email" 0 "$(find "$TMP/github/me" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')"

# Clone failure blocks everything.
setup_org
rm -rf "$TMP/src/second"
WORK_DIR="" run main
assert_eq "clone failure fails the run" 1 "$STATUS"
assert_eq "nothing is pushed on a clone failure" 0 "$(find "$TMP/github/me" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')"

# Dry run clones and scans but never pushes.
setup_org
WORK_DIR="" run main --dry-run
assert_eq "dry run succeeds" 0 "$STATUS"
assert_contains "dry run lists repos" "$OUT" "would back up 2 repos"
assert_eq "dry run pushes nothing" 0 "$(find "$TMP/github/me" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')"

# Empty org is an error.
ORG_JSON='[]'
WORK_DIR="" run main --dry-run
assert_eq "no public repos fails" 1 "$STATUS"

# Push failure of one repo is reported and exits non-zero but others still push.
setup_org
git init -q --bare "$TMP/github/me/good.git"
# A pre-receive hook that rejects pushes. File permissions would not work
# because root ignores them.
printf '#!/bin/sh\necho rejected >&2\nexit 1\n' >"$TMP/github/me/good.git/hooks/pre-receive"
chmod +x "$TMP/github/me/good.git/hooks/pre-receive"
WORK_DIR="" run main
assert_eq "push failure exits non-zero" 1 "$STATUS"
assert_contains "failure is listed" "$OUT" "FAILED (1)"
[[ -d $TMP/github/me/second.git ]] && pass "other repos still pushed" || fail "other repos still pushed"

# ---------------------------------------------------------------------------
echo "Task 4: unmanaged GitHub repos"

setup_org
ORG_JSON=$(jq -cn --arg d "$TMP/src" '[
  {name:"good", clone_url:"\($d)/good", private:false, empty:false, default_branch:"main"},
  {name:"second", clone_url:"\($d)/second", private:false, empty:false, default_branch:"main"},
  {name:"Hidden", clone_url:"x", private:true, empty:false, default_branch:"main"},
  {name:"blank", clone_url:"x", private:false, empty:true, default_branch:"main"}]')
EXTRA_GH_REPOS='[
  {"name":"hidden","fork":false,"private":false},
  {"name":"gone","fork":false,"private":true},
  {"name":"blank","fork":false,"private":false},
  {"name":"someone-elses","fork":true,"private":false}]'
WORK_DIR="" run main
assert_contains "report header" "$OUT" "not managed by this backup"
assert_contains "public repo now private in Gitea is flagged" "$OUT" "!! hidden [PUBLIC on GitHub]: now private in Gitea"
assert_contains "repo missing in Gitea is listed" "$OUT" "gone [private on GitHub]: not found in the Gitea org"
assert_contains "empty repo is explained" "$OUT" "blank [PUBLIC on GitHub]: empty in Gitea"
assert_not_contains "forks are ignored" "$OUT" "someone-elses"
assert_not_contains "managed repos are not reported" "$OUT" "good [PUBLIC"

EXTRA_GH_REPOS='[]'
WORK_DIR="" run main
assert_not_contains "no section when nothing is unmanaged" "$OUT" "not managed by this backup"

# ---------------------------------------------------------------------------
echo
echo "$PASS passed, $FAIL failed"
((FAIL == 0))
