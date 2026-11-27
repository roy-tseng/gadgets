# AGENTS.md

Guidance for AI coding agents working in this repository.

## What this repo is

Personal daily-operation scripts in `shell-scripts/`. There is no build step and no test suite; verify changes by running the scripts.

## Rules

- **Keep bash and PowerShell versions in sync.** Every script that has both a `.sh` and a `.ps1` version (`synpjs`, `qk-tunnel`) must keep the same features, arguments, output and messages. A change to one must be made to the other in the same change.
- **Bash scripts must run on Bash 3.2** (macOS default) as well as Bash 4+ and Git Bash on Windows: no associative arrays, no `mapfile`/`readarray`, no `${var,,}`. Use portable `date`/`sed` usage, or do the work inside `gh --jq`.
- **PowerShell scripts target PowerShell 7+** (`#Requires -Version 7.0`). Do not use features newer than 7.0 without a fallback (for example, `ConvertFrom-Json -DateKind` needs 7.5).
- **Comments and terminal messages in scripts are Traditional Chinese (Taiwan).** `readme.md` is English.
- **Help text alignment:** CJK characters take two terminal columns; pad `-h` output by display width so the description column lines up.
- **No `jq` dependency.** Use `gh`'s built-in `--jq` / `-q`.
- **Update `readme.md`** when a script's arguments, modes or requirements change.

## Git

- Commit only when asked. Commits go directly to `master`.
- Do not add `Co-Authored-By` or any other AI attribution lines to commit messages or PR descriptions. The author is the repo owner only.
- Never commit `repos.txt`, `orgs.txt` (listed in `.gitignore`) or any token or credential.

## Verifying changes

- `bash -n shell-scripts/<script>.sh` for a syntax check, then run the script.
- Run the `.ps1` with `pwsh -NoProfile -File shell-scripts/<script>.ps1 ...`.
- Do not start a real Cloudflare tunnel to test `qk-tunnel`: it exposes a local service publicly. Test the argument and precondition checks only.
