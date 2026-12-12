# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [2.1.1] - 2026-12-12

### Fixed

- `start` now refuses to run when torsystem is not installed (missing the boot
  kill-switch unit or the `torsystem-managed` block in `torrc`). Previously,
  running `start` after `uninstall` could re-apply routing if the managed block
  had not been removed.
- `uninstall` now recognises the managed `torrc` block even when ports, networks
  or line endings changed after installation, and returns an error with the
  remaining lines instead of claiming success when cleanup was incomplete.

## [2.1.0] - 2026-12-12

### Added

- Added an `uninstall` command (CLI and TUI) that removes torsystem's `torrc`
  entries, state, firewall snapshots, installed script copy and boot kill-switch
  unit while leaving packages installed. It asks for confirmation, refuses to run
  while routing is active, and restores Tor's boot enablement when the pre-install
  state was recorded.

### Changed

- `install` now records whether the `tor` service was already enabled at boot, so
  `uninstall` can restore that state accurately.

## [2.0.0] - 2026-12-09

### Added

- `status` now reports a distinct `FAIL-CLOSED` state when only the minimal
  loopback-only `DROP` fallback is installed, instead of claiming `ACTIVE`, and
  explains that `start` repairs it or `stop` restores normal networking.

### Changed

- The boot kill switch now recovers a missing or invalid firewall backend
  marker by inferring it from surviving `torsystem` rules, then persists it so
  `stop` can tear the rules down; previously this failed open.
- The boot kill switch now falls back to the other available firewall backend
  when the preferred tool (`nft` or `iptables`) is missing, instead of exiting
  before any protection is applied.
- `start` now repairs a fail-closed or stale rule set without disabling the
  kill switch: the old rules stay active while Tor restarts and bootstraps, and
  only the Tor user is temporarily allowed through the minimal fallback so Tor
  can reconnect.
- `nftables` rule sets are now replaced atomically (`delete` and recreate in a
  single transaction), removing the window in which no rules were active.
- When switching firewall backends, the new backend is applied before the old
  one is removed, so traffic is never left unprotected during the switch.
- Repairs no longer overwrite the pre-`torsystem` firewall snapshots.

### Fixed

- TCP DNS is no longer redirected to Tor's `DNSPort`, which only serves UDP;
  external TCP DNS now goes through `TransPort` like other TCP traffic, while
  private-network DNS remains exempt.
- `is_active` now requires the complete rule set, including the NAT redirect
  chain, instead of only the table/chain marker, so a degraded fail-closed
  state is no longer reported as `ACTIVE` and `start` can repair it.
- IPv6 protection is left untouched when its chain is already complete, so
  rebuilding IPv4 rules cannot briefly expose IPv6.
- Firewall setup failures during `start` now end in a fail-closed state instead
  of removing all rules and restoring normal networking.
- A partial failure while removing stale `iptables` chains now installs an
  explicit fail-closed rule instead of leaving protection in an unknown state.

## [1.8.2] - 2026-12-08

### Fixed

- Fixed an IPv6 leak in the boot kill switch when the `iptables` backend cannot
  restore its `ip6tables` rules: IPv6 is now fail-closed via `ip6tables`, and if
  that is unavailable, IPv6 is disabled in the kernel instead of being left
  unrestricted.
- Restored only the IPv6 sysctls that `torsystem` changed, so interfaces the user
  had already disabled stay disabled after `stop`.

## [1.8.1] - 2026-11-02

### Added

- Added `exit-node show` to display the configured exit location in the CLI and
  TUI Advanced Settings menu.

### Changed

- Require Tor routing to be active before changing or clearing the preferred
  exit country; displaying the selection remains available while stopped.

## [1.8.0] - 2026-11-01

### Added

- Added the `exit-node <CC|any>` CLI command to set or clear the preferred Tor exit country.

## [1.7.1] - 2026-10-28

### Fixed

- Resolved conflicting intervals error in `nftables` by removing `VIRT_NET` (`10.192.0.0/10`) from `non_tor_nets` (as it is a subset of `10.0.0.0/8`).
- Added explicit TCP redirection for `VIRT_NET` before non-Tor network exemptions, ensuring `.onion` addresses route properly through Tor.

## [1.7.0] - 2026-10-26

### Added

- Native `nftables` support with dual-backend auto-detection, prioritizing `nftables` and falling back to legacy `iptables`.
- Dedicated `inet torsystem` table providing unified IPv4 and IPv6 leak protection, fail-closed kill switch, and clean atomic rule teardown.
- Persistent boot kill switch support for `nftables` via `torsystem-killswitch.service`.
- Manual firewall backend override via `TORSYSTEM_BACKEND` environment variable (`nftables` or `iptables`).

### Changed

- `status` and `check` commands now detect and display the active firewall backend, providing tailored diagnostics (`nft` or `iptables`).
- Prerequisites installation now includes `nftables` across `pacman`, `apt`, and `dnf`.
- Updated documentation and removed requirement for Arch Linux users to disable `nftables.service`.

## [1.6.1] - 2026-10-22

### Fixed

- Legacy firewall restore now actually reads the saved ruleset. Background jobs
  get `/dev/null` on stdin, so the old redirect made `iptables-restore` a
  silent no-op and left old rules behind after `stop`.
- Boot kill switch now fails closed: if the full IPv4 rule set cannot be
  restored, a minimal loopback-only `DROP` policy is applied instead. An IPv6
  failure no longer skips IPv4 protection.
- `status` without `sudo` reports `ACTIVE (unverified)` from the state file
  instead of a misleading `INACTIVE`.
- `wait_for_ports_listening` no longer produces a false negative from a
  `pipefail`/SIGPIPE interaction.

## [1.6.0] - 2026-10-19

### Added

- Persistent Tor kill switch: a systemd unit restores the firewall rules before
  networking starts on boot whenever routing was active.

### Changed

- Routing state and firewall backend are tracked on disk so the kill switch can
  recover after a reboot or an interrupted `start`.

## [1.5.1] - 2026-10-07

### Added

- `update` command to check GitHub for a newer release.

### Changed

- Improved Tor bootstrap detection and handling.

## [1.4.0] - 2026-10-05

### Added

- `about` command and a TUI About menu showing the installed version, with an
  update check.

## [1.3.2] - 2026-10-04

### Security

- Tor's control port now uses cookie authentication and listens only on
  `127.0.0.1`.

### Fixed

- Safer firewall snapshot handling: atomic temp files and restrictive
  permissions.

## [1.3.1] - 2026-10-04

### Changed

- Reworked firewall handling around dedicated `TORSYSTEM_OUT`, `TORSYSTEM_NAT`
  and `TORSYSTEM6_OUT` chains instead of restoring full firewall snapshots.
- Added ownership checks so the script refuses to touch conflicting chains.

## [1.3.0] - 2026-09-03

### Added

- IPv6 leak protection: all outbound IPv6 traffic is blocked while routing is
  active, with loopback exempted.

## [1.2.0] - 2026-08-29

### Added

- Advanced settings menu with exit-node country selection: a quick list, a
  custom two-letter country code, or any country.

### Fixed

- Reliability improvements and a fix for stray carriage returns (`^M`).

## [1.1.0] - 2026-08-27

### Added

- Interactive TUI built on `whiptail`/`dialog`.

## [1.0.0] - 2026-08-26

### Added

- Initial release: transparent system-wide TCP and DNS routing through Tor via
  `iptables`, with `install`, `start`, `stop`, `restart`, `status` and `check`
  commands, multi-distro package detection, and a built-in leak check.

[Unreleased]: https://github.com/amgpulse/torsystem/compare/v2.1.1...HEAD
[2.1.1]: https://github.com/amgpulse/torsystem/compare/v2.1.0...v2.1.1
[2.1.0]: https://github.com/amgpulse/torsystem/compare/v2.0.0...v2.1.0
[2.0.0]: https://github.com/amgpulse/torsystem/compare/v1.8.2...v2.0.0
[1.8.2]: https://github.com/amgpulse/torsystem/compare/v1.8.1...v1.8.2
[1.8.1]: https://github.com/amgpulse/torsystem/compare/v1.8.0...v1.8.1
[1.8.0]: https://github.com/amgpulse/torsystem/compare/v1.7.1...v1.8.0
[1.7.1]: https://github.com/amgpulse/torsystem/compare/v1.7.0...v1.7.1
[1.7.0]: https://github.com/amgpulse/torsystem/compare/v1.6.1...v1.7.0
[1.6.1]: https://github.com/amgpulse/torsystem/compare/v1.6.0...v1.6.1
[1.6.0]: https://github.com/amgpulse/torsystem/compare/v1.5.1...v1.6.0
[1.5.1]: https://github.com/amgpulse/torsystem/compare/v1.4.0...v1.5.1
[1.4.0]: https://github.com/amgpulse/torsystem/compare/v1.3.2...v1.4.0
[1.3.2]: https://github.com/amgpulse/torsystem/compare/v1.3.1...v1.3.2
[1.3.1]: https://github.com/amgpulse/torsystem/compare/v1.3.0...v1.3.1
[1.3.0]: https://github.com/amgpulse/torsystem/compare/v1.2.0...v1.3.0
[1.2.0]: https://github.com/amgpulse/torsystem/compare/v1.1.0...v1.2.0
[1.1.0]: https://github.com/amgpulse/torsystem/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/amgpulse/torsystem/releases/tag/v1.0.0
