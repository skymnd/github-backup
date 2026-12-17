#!/usr/bin/env bash
#
# Back up the public repositories of a Gitea organisation to GitHub.
#
# Phase 1: list public repos, mirror-clone each one, scan the full history
#          with gitleaks. Any finding (or clone error) aborts the run before
#          anything is published.
# Phase 2: create missing GitHub repos and push branches and tags.
#
# Usage: backup.sh [--dry-run]
#
# Environment:
#   GITEA_URL          Base URL of Gitea, e.g. https://gitea.example.com   (required)
#   GITEA_ORG          Organisation to back up                              (default: home)
#   GH_USER            GitHub account that receives the mirrors             (required to push)
#   GH_BACKUP_TOKEN    Fine-grained PAT for that account                    (required to push)
#   HOMELAB_DOMAIN     Domain that must never appear in published history   (required)
#   DRY_RUN            "true" is the same as --dry-run
#   GITLEAKS_BIN       gitleaks binary (default: gitleaks)
#   WORK_DIR           Scratch directory (default: a temporary directory)

set -euo pipefail
shopt -s inherit_errexit

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(dirname "$SCRIPT_DIR")

GITEA_ORG=${GITEA_ORG:-home}
GH_API_URL=${GH_API_URL:-https://api.github.com}
GH_GIT_BASE=${GH_GIT_BASE:-https://github.com}
GITLEAKS_BIN=${GITLEAKS_BIN:-gitleaks}
GITLEAKS_BASE_CONFIG=${GITLEAKS_BASE_CONFIG:-$REPO_ROOT/gitleaks.base.toml}
GITLEAKS_IGNORE_PATH=${GITLEAKS_IGNORE_PATH:-$REPO_ROOT/.gitleaksignore}
DRY_RUN=${DRY_RUN:-false}
# Some firewalls limit how many new connections one IP may open in a short
# time. Pause between clones and back off (10s, 20s, 40s) before retrying.
CLONE_INTERVAL=${CLONE_INTERVAL:-2}
CLONE_RETRY_DELAY=${CLONE_RETRY_DELAY:-10}
CLONE_ATTEMPTS=${CLONE_ATTEMPTS:-4}

# Internal IPs (RFC1918 private ranges) must not be published.
INTERNAL_IP_REGEX='\b(?:10\.\d{1,3}\.\d{1,3}\.\d{1,3}|192\.168\.\d{1,3}\.\d{1,3}|172\.(?:1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3})\b'

WORK_DIR=${WORK_DIR:-}
OWN_WORK_DIR=
ASKPASS=
GH_AUTH_FILE=
GH_BODY=
ALL_REPOS_FILE=

# Result tracking for the summary.
CREATED=()
UPDATED=()
FAILED=()
WARNINGS=()
REPO_STATE=
GH_DEFAULT_BRANCH=

log() { printf '%s\n' "$*" >&2; }
die() {
  log "ERROR: $*"
  exit 1
}

is_true() {
  case "${1,,}" in
    true | 1 | yes) return 0 ;;
    *) return 1 ;;
  esac
}

cleanup() {
  if [[ -n $OWN_WORK_DIR && -n $WORK_DIR && -d $WORK_DIR ]]; then
    rm -rf "$WORK_DIR"
  fi
}

init_workdir() {
  if [[ -z $WORK_DIR ]]; then
    WORK_DIR=$(mktemp -d)
    OWN_WORK_DIR=1
  fi
  mkdir -p "$WORK_DIR/mirrors" "$WORK_DIR/reports"
  chmod 700 "$WORK_DIR"

  # git asks this script for credentials, so tokens never appear in URLs,
  # process arguments or logs.
  ASKPASS="$WORK_DIR/askpass.sh"
  cat >"$ASKPASS" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  Username*) printf '%s\n' "$ASKPASS_USER" ;;
  *) printf '%s\n' "$ASKPASS_PASS" ;;
esac
EOF
  chmod 700 "$ASKPASS"

  GH_BODY="$WORK_DIR/gh_body.json"
  ALL_REPOS_FILE="$WORK_DIR/gitea_repos.json"

  # curl reads the Authorization header from a file so the token is not
  # visible in the process list.
  GH_AUTH_FILE=
  if [[ -n ${GH_BACKUP_TOKEN:-} ]]; then
    GH_AUTH_FILE="$WORK_DIR/github.curl"
    (umask 077 && printf 'header = "Authorization: Bearer %s"\n' "$GH_BACKUP_TOKEN" >"$GH_AUTH_FILE")
  fi
}

# ---------------------------------------------------------------------------
# Gitea
# ---------------------------------------------------------------------------

# GET a Gitea API URL and print the body. Replaced by stubs in tests.
gitea_get() {
  curl -fsS --max-time 30 --retry 5 --retry-delay 5 --retry-all-errors \
    -H 'Accept: application/json' "$1"
}

# Print every repo of the org as one JSON array (all pages).
fetch_org_repos() {
  local page=1 body count all='[]'
  while ((page <= 500)); do
    body=$(gitea_get "${GITEA_URL%/}/api/v1/orgs/$GITEA_ORG/repos?page=$page&limit=50") || return 1
    if ! jq -e 'type == "array"' >/dev/null <<<"$body"; then
      log "Unexpected Gitea response for page $page (is GITEA_ORG correct?)"
      return 1
    fi
    count=$(jq 'length' <<<"$body")
    ((count > 0)) || break
    all=$(jq -cs '.[0] + .[1]' <(printf '%s' "$all") <(printf '%s' "$body"))
    page=$((page + 1))
  done
  printf '%s\n' "$all"
}

# Read the org JSON on stdin, print "name<TAB>clone_url<TAB>default_branch"
# for repos that are public and not empty.
filter_public_repos() {
  jq -r '.[]
    | select(.private == false and .empty == false)
    | [.name, .clone_url, (.default_branch // "")]
    | @tsv'
}

# ---------------------------------------------------------------------------
# Mirror clone and secret scan
# ---------------------------------------------------------------------------

valid_repo_name() { [[ $1 =~ ^[A-Za-z0-9._-]+$ && $1 != . && $1 != .. ]]; }

# git wrapper: run_git_auth USER PASS git-args...
run_git_auth() {
  local user=$1 pass=$2
  shift 2
  GIT_ASKPASS="$ASKPASS" GIT_TERMINAL_PROMPT=0 ASKPASS_USER="$user" ASKPASS_PASS="$pass" \
    git -c credential.helper= "$@"
}

# Clone with retries and exponential backoff. Git's own error message is left
# in the log.
mirror_clone() {
  local name=$1 url=$2 dest="$WORK_DIR/mirrors/$1.git"
  local attempt max=$CLONE_ATTEMPTS delay=$CLONE_RETRY_DELAY
  for ((attempt = 1; attempt <= max; attempt++)); do
    rm -rf "$dest"
    if GIT_TERMINAL_PROMPT=0 git -c credential.helper= clone --mirror --quiet "$url" "$dest"; then
      return 0
    fi
    if ((attempt < max)); then
      log "  $name: clone attempt $attempt of $max failed, retrying in ${delay}s"
      sleep "$delay"
      delay=$((delay * 2))
    fi
  done
  return 1
}

# Write the gitleaks config: the generic base config plus rules for the
# private domain and internal IPs. Those values come from the environment so
# this public repository never contains them.
build_gitleaks_config() {
  local out=$1
  local domain=${HOMELAB_DOMAIN:-}

  [[ -n $domain ]] || die "HOMELAB_DOMAIN is required (the domain rule protects against publishing it)"
  [[ $domain =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || die "HOMELAB_DOMAIN contains unexpected characters"
  [[ -f $GITLEAKS_BASE_CONFIG ]] || die "Missing $GITLEAKS_BASE_CONFIG"

  local escaped=${domain//./\\.}
  {
    cat "$GITLEAKS_BASE_CONFIG"
    printf '\n[[rules]]\nid = "homelab-domain"\ndescription = "Homelab domain name"\n'
    printf "regex = '''(?i)%s'''\n" "$escaped"
    printf 'keywords = ["%s"]\n' "${domain,,}"
    printf '\n[[rules]]\nid = "internal-ip"\ndescription = "Internal IP address"\n'
    printf "regex = '''%s'''\n" "$INTERNAL_IP_REGEX"
    printf 'keywords = ["10.", "172.", "192.168."]\n'
  } >"$out"
}

# Scan one mirrored repo. Returns 0 (clean), 2 (findings), 1 (error).
# Only rule, file, line and short commit are printed, never matched values.
scan_repo() {
  local name=$1
  local dir="$WORK_DIR/mirrors/$name.git"
  local report="$WORK_DIR/reports/$name.json"
  local errfile="$WORK_DIR/reports/$name.err"
  local rc=0
  local -a args=(
    git --no-banner --redact --exit-code 2
    "--log-opts=--branches --tags"
    --config "$WORK_DIR/gitleaks.toml"
    --report-format json --report-path "$report"
  )
  if [[ -f $GITLEAKS_IGNORE_PATH ]]; then
    args+=(--gitleaks-ignore-path "$GITLEAKS_IGNORE_PATH")
  fi

  "$GITLEAKS_BIN" "${args[@]}" "$dir" >/dev/null 2>"$errfile" || rc=$?

  case $rc in
    0) return 0 ;;
    2)
      jq -r --arg repo "$name" '.[] | "  \($repo): \(.RuleID) in \(.File):\(.StartLine) (commit \(.Commit[0:7]))\n      ignore with: \(.Fingerprint)"' "$report" >&2
      return 2
      ;;
    *)
      log "  $name: gitleaks failed (exit $rc)"
      sed 's/^/    /' "$errfile" >&2
      return 1
      ;;
  esac
}

# Fail if any commit on a branch or tag has a Gmail author or committer
# address. gitleaks only scans contents, and GitHub rejects pushes that expose
# a private email. Returns 0 (clean) or 2 (findings). The address itself is
# not printed.
check_commit_emails() {
  local name=$1 dir="$WORK_DIR/mirrors/$1.git" hits
  hits=$(git -C "$dir" log --branches --tags --format='%h%x09%ae%x09%ce' |
    awk -F '\t' -v repo="$name" '
      function bad(e) { return tolower(e) ~ /@(gmail|googlemail)\.com$/ }
      bad($2) || bad($3) {
        f = bad($2) && bad($3) ? "author and committer" : (bad($2) ? "author" : "committer")
        printf "  %s: Gmail %s email in commit %s\n", repo, f, $1
      }')
  [[ -z $hits ]] && return 0
  printf '%s\n' "$hits" >&2
  log "  $name: rewrite these commits (git filter-repo --mailmap) before they can be published"
  return 2
}

# ---------------------------------------------------------------------------
# GitHub
# ---------------------------------------------------------------------------

# Call the GitHub API. Prints the HTTP status code; the body is in $GH_BODY.
# Replaced by stubs in tests.
github_api() {
  local method=$1 path=$2 data=${3:-}
  local -a args=(
    -sS -o "$GH_BODY" -w '%{http_code}' -X "$method" --config "$GH_AUTH_FILE"
    -H 'Accept: application/vnd.github+json'
    -H 'X-GitHub-Api-Version: 2022-11-28'
  )
  if [[ -n $data ]]; then
    args+=(-H 'Content-Type: application/json' --data "$data")
  fi
  curl "${args[@]}" "${GH_API_URL%/}$path"
}

# Make sure GH_USER/$1 exists. Sets REPO_STATE (exists|created) and
# GH_DEFAULT_BRANCH.
ensure_github_repo() {
  local name=$1 code payload
  REPO_STATE=
  GH_DEFAULT_BRANCH=
  code=$(github_api GET "/repos/$GH_USER/$name") || {
    log "  $name: GitHub request failed"
    return 1
  }
  case $code in
    200)
      REPO_STATE=exists
      GH_DEFAULT_BRANCH=$(jq -r '.default_branch // ""' "$GH_BODY")
      if [[ $(jq -r '.private' "$GH_BODY") == true ]]; then
        WARNINGS+=("$name: GitHub repo is private (left unchanged, backups are only meant to be public)")
      fi
      ;;
    404)
      payload=$(jq -cn --arg n "$name" '{name: $n, private: false, description: "Backup mirror of a self-hosted Gitea repository"}')
      code=$(github_api POST "/user/repos" "$payload") || {
        log "  $name: GitHub create request failed"
        return 1
      }
      if [[ $code != 201 ]]; then
        log "  $name: could not create GitHub repo (HTTP $code: $(jq -r '.message // "no message"' "$GH_BODY"))"
        return 1
      fi
      REPO_STATE=created
      GH_DEFAULT_BRANCH=$(jq -r '.default_branch // ""' "$GH_BODY")
      ;;
    *)
      log "  $name: unexpected GitHub response (HTTP $code: $(jq -r '.message // "no message"' "$GH_BODY" 2>/dev/null))"
      return 1
      ;;
  esac
}

# Force-push branches and tags. Pull request refs are never pushed because
# GitHub rejects them. --prune removes branches and tags deleted in Gitea.
push_repo() {
  local name=$1
  local dir="$WORK_DIR/mirrors/$name.git"
  local url="${GH_GIT_BASE%/}/$GH_USER/$name.git"
  run_git_auth x-access-token "${GH_BACKUP_TOKEN:-}" -C "$dir" push --quiet --prune --force "$url" \
    '+refs/heads/*:refs/heads/*' '+refs/tags/*:refs/tags/*'
}

# Keep GitHub's default branch in line with Gitea's. Only a warning on failure.
sync_default_branch() {
  local name=$1 branch=$2 dir="$WORK_DIR/mirrors/$1.git" code
  [[ -n $branch && $branch != "$GH_DEFAULT_BRANCH" ]] || return 0
  git -C "$dir" show-ref --verify --quiet "refs/heads/$branch" || return 0
  code=$(github_api PATCH "/repos/$GH_USER/$name" "$(jq -cn --arg b "$branch" '{default_branch: $b}')") || code=000
  if [[ $code != 200 ]]; then
    WARNINGS+=("$name: could not set GitHub default branch to $branch (HTTP $code)")
  fi
}

# Print every repo owned by the GitHub user as one JSON array.
github_list_owned() {
  local page=1 code count all='[]'
  while ((page <= 100)); do
    code=$(github_api GET "/user/repos?affiliation=owner&per_page=100&page=$page") || return 1
    [[ $code == 200 ]] || {
      log "GitHub repo listing failed (HTTP $code)"
      return 1
    }
    count=$(jq 'length' "$GH_BODY")
    ((count > 0)) || break
    all=$(jq -cs '.[0] + .[1]' <(printf '%s' "$all") "$GH_BODY")
    page=$((page + 1))
  done
  printf '%s\n' "$all"
}

# Report GitHub repos that are not managed by this job. Never changes them.
# Args: JSON array of managed repo names. Needs ALL_REPOS_FILE.
report_unmanaged() {
  local managed_json=$1 owned lines
  owned=$(github_list_owned) || {
    log "Skipping unmanaged repo report (could not list GitHub repos)"
    return 0
  }
  lines=$(jq -r --slurpfile gitea "$ALL_REPOS_FILE" --argjson managed "$managed_json" '
    ($managed | map(ascii_downcase)) as $m
    | ($gitea[0] | map({key: (.name | ascii_downcase), value: .}) | from_entries) as $g
    | .[]
    | select(.fork | not)
    | select((.name | ascii_downcase) as $n | any($m[]; . == $n) | not)
    | ($g[.name | ascii_downcase]) as $gr
    | (if .private then "private" else "PUBLIC" end) as $vis
    | (if $gr == null then "not found in the Gitea org (deleted, renamed, or private and hidden from this token)"
       elif $gr.private then "now private in Gitea"
       elif $gr.empty then "empty in Gitea"
       else "not selected for backup" end) as $why
    | (if $vis == "PUBLIC" and $gr != null and $gr.private then "!! " else "   " end)
      + "\(.name) [\($vis) on GitHub]: \($why)"' <<<"$owned")
  [[ -n $lines ]] || return 0
  echo
  echo "GitHub repos not managed by this backup (left untouched):"
  echo "$lines"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------

print_list() {
  local title=$1
  shift
  (($# > 0)) || return 0
  echo "$title (${#}):"
  printf '  %s\n' "$@"
}

main() {
  local dry_run=false
  is_true "$DRY_RUN" && dry_run=true
  while (($# > 0)); do
    case $1 in
      --dry-run) dry_run=true ;;
      -h | --help)
        sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
        return 0
        ;;
      *) die "Unknown argument: $1" ;;
    esac
    shift
  done

  [[ -n ${GITEA_URL:-} ]] || die "GITEA_URL is required"
  if [[ $dry_run != true ]]; then
    [[ -n ${GH_USER:-} ]] || die "GH_USER is required"
    [[ -n ${GH_BACKUP_TOKEN:-} ]] || die "GH_BACKUP_TOKEN is required"
  fi

  init_workdir
  trap cleanup EXIT
  build_gitleaks_config "$WORK_DIR/gitleaks.toml"

  # Phase 1: discover, clone, scan.
  log "Listing repos in ${GITEA_URL%/}/$GITEA_ORG ..."
  fetch_org_repos >"$ALL_REPOS_FILE" || die "Could not list Gitea repos"

  local -a names=() urls=() branches=()
  local name url branch
  while IFS=$'\t' read -r name url branch; do
    valid_repo_name "$name" || die "Refusing repo with unexpected name: $name"
    names+=("$name")
    urls+=("$url")
    branches+=("$branch")
  done < <(filter_public_repos <"$ALL_REPOS_FILE")

  ((${#names[@]} > 0)) || die "No public repos found in $GITEA_ORG (wrong org, or the API is hiding repos)"
  log "Found ${#names[@]} public repos"

  local i clone_failures=0 findings=0 scan_errors=0 rc
  for i in "${!names[@]}"; do
    ((i == 0)) || sleep "$CLONE_INTERVAL"
    log "Cloning ${names[i]}"
    if ! mirror_clone "${names[i]}" "${urls[i]}"; then
      log "  ${names[i]}: clone failed"
      clone_failures=$((clone_failures + 1))
    fi
  done
  ((clone_failures == 0)) || die "$clone_failures repo(s) could not be cloned. Nothing was pushed."

  log "Scanning full history for secrets, the homelab domain, internal IPs and Gmail addresses ..."
  # Content findings (gitleaks) and commit email findings both block the push.
  local email_rc
  for i in "${!names[@]}"; do
    rc=0
    scan_repo "${names[i]}" || rc=$?
    email_rc=0
    check_commit_emails "${names[i]}" || email_rc=$?
    if ((rc == 2 || (rc == 0 && email_rc == 2))); then
      findings=$((findings + 1))
    elif ((rc != 0)); then
      scan_errors=$((scan_errors + 1))
    fi
  done
  if ((findings > 0 || scan_errors > 0)); then
    die "Scan failed ($findings repo(s) with findings, $scan_errors scan error(s)). Nothing was pushed."
  fi
  log "All ${#names[@]} repos are clean"

  local managed_json
  managed_json=$(printf '%s\n' "${names[@]}" | jq -R . | jq -cs .)

  if [[ $dry_run == true ]]; then
    echo "Dry run: would back up ${#names[@]} repos to GitHub:"
    printf '  %s\n' "${names[@]}"
    if [[ -n ${GH_BACKUP_TOKEN:-} && -n ${GH_USER:-} ]]; then
      report_unmanaged "$managed_json"
    fi
    return 0
  fi

  # Phase 2: publish.
  for i in "${!names[@]}"; do
    name=${names[i]}
    branch=${branches[i]}
    log "Pushing $name"
    if ! ensure_github_repo "$name"; then
      FAILED+=("$name")
      continue
    fi
    if push_repo "$name"; then
      if [[ $REPO_STATE == created ]]; then CREATED+=("$name"); else UPDATED+=("$name"); fi
      sync_default_branch "$name" "$branch"
    else
      log "  $name: push failed"
      FAILED+=("$name")
    fi
  done

  echo
  echo "Backup summary for $GH_USER:"
  print_list "Created" "${CREATED[@]}"
  print_list "Updated" "${UPDATED[@]}"
  print_list "Warnings" "${WARNINGS[@]}"
  print_list "FAILED" "${FAILED[@]}"
  report_unmanaged "$managed_json"

  ((${#FAILED[@]} == 0)) || return 1
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
  main "$@"
fi
