# GitHub backup

This Gitea Actions workflow backs up every **public** repository in the Gitea
organisation that owns this repo to public repositories on a personal GitHub
account (`<user>/<repo>`). It runs nightly at 03:00 UTC and on manual dispatch.

Each run:

1. Lists the organisation's repositories through the Gitea API. Private and
   empty repositories are skipped.
2. Mirror-clones every repository and scans the full history (all branches and
   tags, including deleted files) with [gitleaks](https://github.com/gitleaks/gitleaks).
   Besides gitleaks' default secret rules, it flags the homelab domain,
   internal IP addresses (RFC1918) and Gmail addresses, because the GitHub
   copies are public. A separate check fails on any commit whose author or
   committer email is a Gmail address, since gitleaks doesn't scan commit
   metadata. To fix those, rewrite the commits with `git filter-repo --mailmap`
   and turn on **Hide email address** in your Gitea profile so web UI merges use
   a noreply address.
3. If **any** repo has a finding or cannot be cloned, the run fails and
   **nothing is pushed**.
4. Otherwise it creates missing GitHub repositories and force-pushes branches
   and tags (deleted branches and tags are pruned). Pull request refs are not
   pushed. GitHub always matches Gitea exactly.
5. Prints a summary, plus a list of GitHub repos that this job does not manage.
   Those repos are never changed or deleted.

A failed run only shows as failed in the repo's **Actions** tab. There are no
notifications yet.

The backup keeps full history, but it is a public copy on GitHub, not a
private backup. Secrets and private data stay out of it by design, so it
doesn't replace a private backup of the Gitea data.

## Required secrets and variables

Set these in the repository's **Settings → Actions → Secrets** or **Variables**.
Gitea does not allow names starting with `GITHUB_` or `GITEA_`.

| Name | Type | Purpose |
| --- | --- | --- |
| `GH_BACKUP_TOKEN` | Secret | GitHub fine-grained personal access token (see below). |
| `GH_USER` | Variable | GitHub account that receives the mirrors. |
| `HOMELAB_DOMAIN` | Variable | Domain name that must never be published, for example `example.com`. The run fails if it appears anywhere in the history. |
| `BACKUP_GITEA_URL` | Optional variable | Gitea base URL if the runner can't use the server URL of the workflow run. |

The job reads Gitea anonymously, so it only sees repos that are public.
Internal IPs are detected with the RFC1918 ranges (`10/8`, `172.16/12`,
`192.168/16`).

## GitHub token

Create a fine-grained token under **GitHub → Settings → Developer settings →
Personal access tokens → Fine-grained tokens**:

- Resource owner: your personal account.
- Repository access: **All repositories** (so it also covers repos the job creates).
- Repository permissions: **Administration: Read and write** (create repos and
  set the default branch) and **Contents: Read and write** (push).
  **Metadata: Read** is added automatically.
- Choose an expiry that fits you and set a reminder.

To rotate it, create a replacement with the same settings, update the
`GH_BACKUP_TOKEN` secret, run the workflow, then revoke the old token.

## Handling scan findings

The failed run's log lists each finding as `repo: rule in file:line (commit)`.
Matched values are never printed. For each finding:

- **A real secret:** rotate it. Removing it from Gitea history is optional, but
  until then every run fails.
- **A private value (domain or IP):** same, remove it from history or accept it
  via the ignore list. Accepting it publishes the value.
- **An internal IP that is fine to publish everywhere:** add it to the
  `[[allowlists]]` regexes in `gitleaks.base.toml`. It is then ignored in every
  repo, file and commit, past and future. The value becomes visible in this
  public repo.
- **A one-off false positive, or a value in an old commit that should stay out
  of this repo:** copy the `ignore with:` fingerprint from the log into
  `.gitleaksignore` and commit it. Fingerprints are `commit:file:rule:line`, so
  they only match that exact finding. A later commit that adds the same value
  again is a new finding.

## Running locally

Needs `bash`, `git`, `jq`, `curl` and `gitleaks`.

```bash
export GITEA_URL=https://gitea.example.com
export GITEA_ORG=home
export HOMELAB_DOMAIN=example.com
scripts/backup.sh --dry-run      # clone and scan only, nothing is pushed

export GH_USER=your-github-user
export GH_BACKUP_TOKEN=...        # pushes for real without --dry-run
scripts/backup.sh
```

Run the tests, which run offline with stubbed APIs and local git remotes:

```bash
tests/run.sh
```

## Updating gitleaks

The workflow downloads the gitleaks release named by `GITLEAKS_VERSION` in
`.gitea/workflows/backup.yml` (for example `v8.30.1`) and verifies it against the
checksums file published with that release. Renovate keeps the version current
through the custom manager in `renovate.json`, which matches the
`# renovate:` comment above the variable. Keep that comment and the
`GITLEAKS_VERSION: "vX.Y.Z"` line format when editing.

## Repos that already exist on GitHub

Existing repos with the same name are reused and overwritten, so they exactly
match Gitea. A private GitHub repo is not changed to public; the summary warns
about it.
