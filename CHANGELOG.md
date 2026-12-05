# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- `SYNC_PROTECT_SECRETS` and `SYNC_PROTECT_PATTERNS`: new files that look like credentials (`.env`, `*.pem`, `id_rsa`, ...) are left out of automatic commits
- `SYNC_NET_TIMEOUT` (default 60 seconds, 0 = no limit): fetch, pull, push and the `gh` calls are time-limited. A repository that times out counts as failed with the reason shown. Needs `timeout` (macOS: `brew install coreutils`); without it the calls run without a limit
- A PowerShell installer (`install.ps1`) for Windows: install, link, update and uninstall git-sync-all from Git Bash or PowerShell, without `make`

### Changed
- A repository whose fetch fails now counts as failed (it used to show as clean), so the run exits with 1. A branch without an upstream is not fetched and is not a failure, and so is a branch whose upstream is on another remote than `SYNC_REMOTE`
- A branch whose upstream is on `SYNC_REMOTE` is pulled from and pushed to that upstream branch, also when the local name differs (local `main` tracking `origin/master`)
- Without a terminal (cron), git and ssh no longer wait for credentials: a missing credential fails the repository at once. An exported `GIT_SSH_COMMAND` or the repository's `core.sshCommand` is kept and only extended with `-o BatchMode=yes`; with `GIT_SSH` set, or with a client that is not OpenSSH (plink), ssh is left alone
- New files that look like credentials are no longer committed automatically by default. Set `SYNC_PROTECT_SECRETS=false` for the previous behaviour
- A config file that is owned by another user, writable by everyone, or in a directory writable by everyone now stops the run instead of being loaded. On macOS a group-writable config file or directory (without sticky bit) is refused as well. Fix with `chmod o-w` (macOS: `chmod g-w`)
- The lock file always lives in `${XDG_STATE_HOME:-~/.local/state}/git-sync-all` (created with mode 700), instead of `$XDG_RUNTIME_DIR` or `/tmp`, so interactive and cron runs use the same lock
- File, repository and path names are shown literally in prompts, lists and the status table
- The minimum Bash version is now documented as 4.3 (namerefs were already in use). On an older Bash the tool stops at once with a clear message instead of an obscure runtime error (`--help` and `--version` still work), and the Windows installer checks for 4.3 as well
- When more than one repository on disk has the same directory name, `--verify` and `--issues` now warn (also with `--quiet`) and keep the first one found (base-directory order, then sorted within a directory) instead of silently picking one

### Deprecated
- Nothing yet

### Removed
- Nothing yet

### Fixed
- A failed fetch is reported as a failure with the reason, instead of showing the repository as clean. Push and tag sync failures now show the reason too
- `--verify` cleanup shows unsaved work (uncommitted files, commits that exist on no remote, stashes, ignored credential files such as `.env`) next to each repository and asks a second time before deleting one that has any
- Answering `q` at a prompt now aborts the whole run: the remaining repositories are left untouched, the summary covers the processed ones, and the exit code is 130
- Ctrl-C and SIGTERM now stop the run (exit 130 and 143) instead of cleaning up and carrying on
- End of input (Ctrl-D) at a prompt counts as quit instead of repeating the prompt forever
- A second instance that exits because another run is active no longer removes that run's lock file
- Two instances that start at the same time can no longer both get the lock, also when an old lock file is left behind
- A lock file that is a symbolic link or contains no valid PID is handled safely
- `--version` and the startup line report the real version again instead of a stale `1.0.0`
- The git version check no longer relies on `grep -P` (GNU-only), so it works with the BSD grep on macOS instead of reporting an empty version
- Temporary files used to capture command output are removed when a run is aborted mid-repository, instead of being left behind
- `--init-config` no longer fails when the configured editor is missing (for example `nano` on Git Bash): it prints the config path to edit by hand instead of exiting under `set -e`
- Shell scripts keep LF line endings on Windows checkouts (`.gitattributes`), so Bash no longer fails with `$'\r': command not found`; PowerShell, `cmd` and `bat` files keep CRLF

### Security
- Nothing yet

## [1.3.1] - 2026-04-01

### Changed
- add CONTRIBUTING.md with development setup and guidelines

## [1.3.0] - 2026-03-31

### Added
- update SYNC_VERIFY_GROUP documentation to support multiple groups
- add SYNC_VERIFY_GROUP config variable for default verify group
- allow multiple groups in inventory filtering with --group option
- add clone URL support to repos.yml for external repos
- detect and offer removal of repos not in inventory

### Fixed
- add screencasts directory to .gitignore
- untracked detection uses all groups, not just --group filter

## [1.2.0] - 2026-03-25

### Added
- add --issues flag to show open GitHub issues per inventory group

### Changed
- fix shfmt formatting (herestring spacing)

### Fixed
- raw escape codes in --status table header
- raw escape codes in --issues output

## [1.1.0] - 2026-03-25

### Added
- add YAML-based repository inventory with --verify mode
- add conflict detection, stash workflow, and automatic recovery

### Changed
- add inventory and --verify documentation to README

### Fixed
- help text shows raw escape codes instead of colors

## [1.0.0] - 2026-02-24

### Added
- Core sync workflow: commit, pull (rebase/merge), push, tag sync
- XDG-compliant configuration file (`~/.config/git-sync-all/config.conf`)
- CLI flags: `--dry-run`, `--status`, `--yes`, `--verbose`, `--quiet`
- Include/exclude filters for repositories (glob patterns)
- `--init-config` to create default configuration
- `--setup-alias` to add `git check` alias
- Lock file to prevent concurrent runs
- Colored output with auto-detection (disable with `--no-color`)
- Modular architecture with separate library files
- Comprehensive test suite (62 tests)
- Makefile with install/uninstall/test/lint/format targets
- GitHub Actions CI pipeline

[Unreleased]: https://github.com/markus-michalski/git-sync-all/compare/v1.3.1...HEAD
[1.0.0]: https://github.com/markus-michalski/git-sync-all/releases/tag/v1.0.0
[1.1.0]: https://github.com/markus-michalski/git-sync-all/releases/tag/v1.1.0
[1.2.0]: https://github.com/markus-michalski/git-sync-all/releases/tag/v1.2.0
[1.3.0]: https://github.com/markus-michalski/git-sync-all/releases/tag/v1.3.0
[1.3.1]: https://github.com/markus-michalski/git-sync-all/releases/tag/v1.3.1
