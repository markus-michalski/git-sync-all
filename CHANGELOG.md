# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Nothing yet

### Changed
- Nothing yet

### Deprecated
- Nothing yet

### Removed
- Nothing yet

### Fixed
- `--version` and the startup log reported 1.3.1 in the 1.4.0 release

### Security
- Nothing yet

## [1.4.0] - 2026-12-05

### Added
- protect credential-like files, harden lock, config and output handling (#21)
- add PowerShell installer for Windows

### Changed
- correct precedence comment in config.conf.example (#28)
- harden CI, add security policy and repo housekeeping (epic #20 phase 5) (#26)
- phase 4 structure cleanup — init, run modes, single scan (#13, #18) (#25)

### Fixed
- correct --version and Bash/grep portability (epic #20 phase 3) (#24)
- reliable remote calls and safer --verify cleanup (epic #20 phase 2)
- robust abort semantics, errexit-safe counters and test gaps (epic #20 phase 1) (#22)
- fall back gracefully when configured editor is missing
- enforce LF line endings for shell scripts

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

[Unreleased]: https://github.com/markus-michalski/git-sync-all/compare/v1.4.0...HEAD
[1.0.0]: https://github.com/markus-michalski/git-sync-all/releases/tag/v1.0.0
[1.1.0]: https://github.com/markus-michalski/git-sync-all/releases/tag/v1.1.0
[1.2.0]: https://github.com/markus-michalski/git-sync-all/releases/tag/v1.2.0
[1.3.0]: https://github.com/markus-michalski/git-sync-all/releases/tag/v1.3.0
[1.3.1]: https://github.com/markus-michalski/git-sync-all/releases/tag/v1.3.1
[1.4.0]: https://github.com/markus-michalski/git-sync-all/releases/tag/v1.4.0
