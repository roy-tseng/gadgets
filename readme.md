# gadgets

This projects contains my daily operation tools.

| Script | Description |
|---|---|
| [shell-scripts/synpjs.sh](shell-scripts/synpjs.sh) | Bulk sync tool for GitHub repos (bash / zsh, Bash 3.2+) |
| [shell-scripts/synpjs.ps1](shell-scripts/synpjs.ps1) | Same as above for PowerShell 7+, with identical features and arguments |
| [shell-scripts/qk-tunnel.sh](shell-scripts/qk-tunnel.sh) | Temporarily exposes a local HTTP service at an HTTPS URL via Cloudflare Quick Tunnel |
| [shell-scripts/qk-tunnel.ps1](shell-scripts/qk-tunnel.ps1) | Same as above for PowerShell 7+ (Windows / macOS / Linux), with identical arguments |

---

## synpjs: GitHub repository sync tool

### Requirements

- [GitHub CLI (`gh`)](https://cli.github.com/), logged in with `repo` and `read:org` scopes (see [Authentication and token troubleshooting](#authentication-and-token-troubleshooting))
- PowerShell 7+ for the PowerShell version (neither version needs `jq`; JSON is handled by `gh`'s built-in `--jq`)
- git access to GitHub over SSH (clones use `sshUrl`)

### Usage

```bash
./synpjs.sh [path ...]           # Mode A: sync the given local repos
./synpjs.sh                      # Mode A or B (see the selection order below)
./synpjs.sh -u [days]            # Mode C: list repos updated in the last N days (default: 3)
./synpjs.sh --updated=14         # Same, for the last 14 days
./synpjs.sh -u [days] sw         # Mode C, then switch local repos to the most recently pushed branch
./synpjs.sh -h                   # Show help
```

The PowerShell version takes the same arguments: replace `./synpjs.sh` with `./synpjs.ps1`.

#### Run it from any directory with a symlink

```bash
mkdir -p ~/.local/bin      # must be in your PATH
ln -s "$(pwd)/shell-scripts/synpjs.sh" ~/.local/bin/synpjs
```

Both versions follow symlinks back to the real script, so `repos.txt` and `orgs.txt` are always read from the directory that contains the script, not from the directory you run it in or the one that holds the link.

Git Bash on Windows copies the file instead of linking it by default, so the copy looks for the configuration files next to itself. Use WSL or a PowerShell symlink there:

```powershell
# Needs an elevated terminal or Developer Mode
New-Item -ItemType SymbolicLink -Path <directory in PATH>/synpjs.ps1 -Target "$PWD/shell-scripts/synpjs.ps1"
```

### Modes

| Mode | Triggered when | What it does | Authentication used |
|---|---|---|---|
| A: sync given repos | Paths are passed, or `repos.txt` exists in the script directory | Runs `git pull --ff-only` on each local path in parallel (duplicate paths are pulled once). A missing or empty directory is cloned first from `git@github.com:<org>/<repo>.git`, where `<org>` and `<repo>` are the last two parts of the path | SSH key (git) |
| B: bulk sync organizations | No arguments and no `repos.txt` | Uses `gh` to list every non-archived repo in each organization, then clones missing ones and pulls existing ones | `gh` token to list repos; SSH key to clone / pull |
| C: list recent updates | `-u` / `--updated` | Lists repos pushed to in the last N days; does not clone or pull anything unless `sw` is added (see [Switching branches](#mode-c-switching-local-repos-with-sw)) | `gh` token; SSH key with `sw` |

> ⚠️ **Selection order**: if `repos.txt` exists in the script directory, running without arguments uses Mode A, never Mode B.
> To run Mode B, rename `repos.txt` or comment out every line in it first.

Modes A and B finish with a summary table (organization, repo, current branch, full path).

### Configuration files (both listed in `.gitignore`)

Both files are read from the directory that contains the script (symlinks are followed). One entry per line; blank lines and lines starting with `#` are ignored.

- `repos.txt`: local repo paths to sync in Mode A, and the repos that `-u sw` may switch. Relative paths here start from the script directory; relative paths passed as arguments start from the current directory
- `orgs.txt`: organizations to sync in Mode B; if missing or empty, every organization the account belongs to is fetched automatically

Other settings:

- `DEFAULT_ROOT_DIR` environment variable: clone root for Mode B, also searched by `-u sw`; repos are placed at `<root>/<org>/<repo>`. Defaults to `$HOME/projects/orgs` for `synpjs.sh`, and `C:/dev/projects/orgs` for `synpjs.ps1`
- `MAX_JOBS` in the script: maximum number of parallel jobs (default: 6)

### Mode C: what counts as "updated"

Covers repos you own, repos where you are a collaborator, and repos in your organizations, both public and private
(it calls the `user/repos` API with `affiliation=owner,collaborator,organization_member` and `visibility=all`).

A repo is listed when its **`pushed_at`** (the time of the most recent push) falls within the last N days.

| Updates `pushed_at` | Does not update `pushed_at` |
|---|---|
| Pushing commits to any branch, not only the default branch | Opening issues, commenting, reviewing PRs |
| Creating / deleting branches, pushing tags | PRs opened from someone else's fork |
| Merging a PR or editing a file on the web | Changing the description, topics or settings |
| Force pushes, and pushes by bots such as GitHub Actions or Dependabot | Stars and forks |

`updated_at` is not used because it also changes on settings edits and stars, so many repos with no code changes would be listed.
Note: repos that a bot pushes to regularly (for example, automated dependency updates) will always appear.

Output columns: last push time (local time), visibility (archived repos are marked `(arch)`), owner, repo name, branch and URL. Rows are sorted alphabetically by owner (case-insensitive), then newest first within each owner.

The branch column shows the **most recently pushed branch**, which is not always the default branch. It takes one extra API call per listed repo (`repos/<owner>/<repo>/activity`, run in parallel). Branch deletions are skipped, and `-` is shown when the branch cannot be determined.

### Mode C: switching local repos with `sw`

`-u [days] sw` prints the list, then switches each matching local repo to the branch shown in the list and fast-forwards it to `origin`. The branch may be one that a teammate or a bot pushed. A branch that does not exist locally is created and tracks `origin/<branch>`.

Local repos are matched by their `origin` URL, not by folder name. They come from the **first source that has entries**; later sources are not searched:

1. `repos.txt`: only the listed paths
2. `orgs.txt`: `DEFAULT_ROOT_DIR/<org>/*` for the listed organizations
3. `DEFAULT_ROOT_DIR/*/*`

| Situation | Result |
|---|---|
| Uncommitted changes, including untracked files | Skipped |
| Detached HEAD, or a rebase / merge / cherry-pick / revert / bisect in progress | Skipped |
| Branch is `-`, or no longer exists on the remote | Skipped |
| No matching local repo in the source | Not processed and never cloned; only counted in one line at the end |
| Already on the branch | Fast-forwarded only |
| Local and remote branches have diverged | Switched, but not updated; a warning is shown |

It never stashes, resets or forces a checkout. The result table shows the previous branch of each repo, so you can go back with `git switch <branch>`.

---

## Authentication and token troubleshooting

### Two separate kinds of authentication

- **git (clone / pull)** uses your SSH key (`git@github.com:...`)
- **`gh` (listing organizations and repos, checking updates)** uses the token saved when you logged in to `gh`

So it is possible for `git pull` on organization repos to work while Modes B and C see no organizations. That means the SSH key is fine and the `gh` token lacks access.

### Automatic warnings

Modes B and C check the `gh` token before running and print a warning in these cases. The warnings do not stop the script, and the token itself is never printed.

- The token is a **fine-grained PAT** (starts with `github_pat_`)
- `gh api user/orgs` returns an empty list
- No token is available (not logged in)

### Why a fine-grained PAT cannot see organizations

A fine-grained PAT is created for **a single resource owner**: your personal account or one organization. If it was created for your personal account, organization repos are invisible: direct lookups return 404, and `gh repo list <org>` returns an empty array without an error.
`gh` uses only one set of credentials at a time, so setting a new token with `gh auth login --with-token` replaces the previous login.

### Getting a token with organization access

**Option 1: browser login (recommended)**

```bash
gh auth login --hostname github.com --web --git-protocol ssh
```

1. The terminal shows an 8-character code; press Enter to open the browser
2. Paste the code on the GitHub page and click **Authorize GitHub CLI**
3. For each organization listed at the bottom of the authorization page: click **Grant** if shown. **Request** means the organization restricts OAuth app access, so an organization admin has to approve it
4. You are done when the terminal shows `✓ Logged in as <account>`. If asked to upload an SSH key and you already have one that works, choose Skip

The default scopes are `repo`, `read:org` and `gist`. If you missed an organization, go to GitHub → Settings → Applications → Authorized OAuth Apps → **GitHub CLI** and click Grant / Request there.

**Option 2: classic PAT** (when a browser is not convenient, for example on a remote host)

1. GitHub → Settings → Developer settings → Personal access tokens → **Tokens (classic)** → Generate new token (classic)
2. Select **`repo`** and **`read:org`**, and set an expiration date
3. If an organization uses SAML SSO, click **Configure SSO** next to the token in the list and authorize that organization
4. Log in, then delete the token file:
   ```bash
   gh auth login --hostname github.com --with-token < token.txt
   ```

### Verify

```bash
gh auth status                          # Token should start with gho_ (browser login) or ghp_ (classic PAT)
gh api user/orgs --jq '.[].login'       # Should list your organizations
./synpjs.sh -u                          # No warnings, and organization repos are listed
```

Replacing the fine-grained PAT in `gh` does not revoke it. If you no longer use it, revoke it under GitHub → Settings → Developer settings → Fine-grained tokens.
