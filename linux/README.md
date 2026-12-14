# Linux updater

`update-everything.sh` version 2.1.1 updates one detected native system package
manager, then Snap, user and system Flatpak installations, and Linuxbrew when
they are present, and finally Composer, WP-CLI, Codex CLI, Claude Code, Flutter, Rust toolchains, and Android SDK packages through
their own updaters. One manager failing does not stop unrelated managers.

Run the script as a normal user. Whole-script root execution is refused; only
individual system operations are elevated through a trusted `sudo` or `doas`
executable. Elevated package-manager commands are resolved from fixed
system-owned locations rather than the caller's `PATH`.

## Options

| Option | Effect |
|---|---|
| `--system-only` | Update only the native system package manager. |
| `--skip-system-update` | Update only Snap, Flatpak, Homebrew, and the self-updating tools. Cannot be combined with `--system-only`. |
| `--skip-self-updating-tools` | Do not update Composer, WP-CLI, Codex CLI, Claude Code, Flutter, Rust toolchains, or Android SDK packages. |
| `--no-cleanup` | Skip unused-dependency and package-cache cleanup. |
| `--include-phased-updates` | Install APT updates that are still being phased in. Held back and reported by default. |
| `--dry-run` | Detect managers and print mutating commands without running them or prompting for elevation. |
| `-h`, `--help` | Show help and exit. |
| `-v`, `--version` | Show version and exit. |

`--skip-system-update` skips native-manager detection and the up-front
privilege check, so nothing prompts at the start. Flatpak user installations
and Homebrew run without privileges. Snap and system-wide Flatpak updates are
still elevated per command, as are a root-owned Composer and WP-CLI, so `sudo`
or `doas` prompts when the script
reaches them (or uses a cached credential). If neither tool is available, those
updates are reported as failed and the others still run.

Homebrew is found on `PATH` first. Its installer adds `brew` to `PATH` only
through shell start-up files, so a run from cron, a systemd timer, or a desktop
launcher might not see it there. When `brew` is not on `PATH`, the script looks
in Homebrew's standard Linux locations, `/home/linuxbrew/.linuxbrew/bin/brew`
and then `~/.linuxbrew/bin/brew`, and runs the one it finds by its full path.

APT uses `upgrade --with-new-pkgs`: required new dependencies may be installed,
but existing packages are not removed by the upgrade itself. The optional
`autoremove` cleanup can remove dependencies APT now considers unused; use
`--no-cleanup` to prevent that and all cache cleanup.

Phased updates are held back by default. Ubuntu phases selected updates to part
of the user base while regressions are monitored, and the script leaves that
mechanism alone rather than opting every machine in. It runs an unprivileged
`apt-get -s upgrade` simulation to learn which packages APT will keep back, and
names each one in a "Held back" section of the summary. Held-back packages do
not fail the run. `--include-phased-updates` sets
`APT::Get::Always-Include-Phased-Updates=true` for the upgrade, which installs
them immediately.

A reboot requirement is reported from `/var/run/reboot-required` or
`/run/reboot-required`, from `needs-restarting -r` exiting `1` where that
command exists, and for a staged rpm-ostree or transactional deployment. The
script never reboots.

The script never changes configured repositories, performs a distribution
release upgrade, installs a package manager, updates project dependencies, or
reboots the system. NixOS flake updates update `/etc/nixos/flake.lock` before
rebuilding, so that system configuration should be backed up or version
controlled.

## Self-updating tools

After the package managers, the script updates these tools through their own
updaters:

| Tool | Command used | Also looked for, when not on `PATH` |
|---|---|---|
| Composer | `composer self-update --no-interaction` | `/usr/local/bin`, `~/.local/bin`, `~/bin` |
| WP-CLI | `wp cli update --yes` | `/usr/local/bin`, `~/.local/bin`, `~/bin` |
| Codex CLI | `codex update` | `~/.local/bin`, `/usr/local/bin` |
| Claude Code | `claude update` | `~/.local/bin` |
| Rust toolchains | `rustup update` | `$CARGO_HOME/bin`, `~/.cargo/bin` |
| Flutter | `flutter upgrade` | `~/develop/flutter`, `~/development/flutter`, `~/flutter` |
| Android SDK packages | `sdkmanager --sdk_root=<SDK> --update` | `$ANDROID_HOME`, `$ANDROID_SDK_ROOT`, `~/Android/Sdk`, Linuxbrew's `share/android-commandlinetools` |

A tool that is not on `PATH`, as when the script runs from cron, a scheduler, or
a desktop launcher, is still found in those locations. Homebrew is found
the same way, as described above.

Each tool is updated according to how it was installed:

- A copy installed through a package manager (Homebrew, Snap, Flatpak, Nix, or
  the distribution's own packages, which own `/usr` outside `/usr/local`) is
  left to that manager and listed as skipped.
- A copy whose file and directory you can write updates itself as you.
- When the `php` that runs WP-CLI is a wrapper that loads Phar
  itself, such as a PHP unpacked into your home directory and started with
  `-n` and `-d extension=...`, `wp cli update` cannot work: it checks each new
  release with the bare PHP executable, which lacks Phar, and reports it as
  "broken". The script then installs the release `wp cli check-update` offers
  itself, from WP-CLI's GitHub releases only, after its published SHA-512 hash
  matches and it runs under that `php`, keeping the file's mode. Only the
  PHAR that wp reports running is replaced, never a launcher script in front of
  it. `curl` must be
  installed in a trusted system directory.
- A Composer or WP-CLI installed for all users, where root owns the file and
  every directory above it and you can write none of them, updates through
  `sudo` or `doas`. It runs with `COMPOSER_ALLOW_SUPERUSER=1` or
  `--allow-root`, and with `PATH` limited to the trusted system directories, so
  PHP must be installed there.
- Any other copy is reported as failed and is never run with administrator
  rights, because a file your account can change would then run as root. A phar
  that you own, or that your group can write, in a root-owned directory such as
  `/usr/local/bin` is the usual case: `sudo chown 0:0 <path>` followed by
  `sudo chmod go-w <path>` lets the script update it through `sudo`.
- Codex CLI, Claude Code, Flutter, rustup, and the Android SDK are never run
  with administrator rights. Their standard input is closed, so that a question
  cannot stall the run.
- Rust toolchains live in your own `~/.rustup`, so `rustup update` runs however
  rustup was installed. When a package manager installed rustup, or you cannot
  write it, `--no-self-update` leaves rustup itself to that manager.
- Every SDK directory that holds installed packages is updated once, with its
  own `cmdline-tools/latest/bin/sdkmanager` where it has one and the one on
  `PATH` otherwise. Package managers update `sdkmanager` but never the packages
  it installed. Standard input is closed, so a new SDK licence is declined
  rather than accepted unseen: accept it with `sdkmanager --licenses`.
- Files count as Homebrew's only when they belong to the Homebrew the script
  runs, so tools inside a second, unused Linuxbrew update themselves like any
  other copy.

`--skip-self-updating-tools` leaves them all alone, and `--system-only` skips
them along with the other additional managers.

## Exit codes

| Code | Meaning |
|---:|---|
| `0` | Every detected update operation completed successfully |
| `1` | At least one detected update operation failed |
| `2` | Invalid or conflicting options, or a system other than Linux |
| `130` | Interrupted by `SIGINT` (Ctrl-C) |
| `143` | Interrupted by `SIGTERM` |

On `SIGINT` or `SIGTERM` the script starts no further manager, prints the
summary of what had completed, failed, or been held back, names the manager
that was interrupted, and exits `130` or `143`. Because Bash waits for the
running command before handling a signal, a `SIGTERM` sent to the script alone
lets the current package-manager command finish first; Ctrl-C reaches that
command as well and stops it.

## Validation limits

The safe shell suite covers options, exit codes, signal handling, root and privilege behavior,
manager selection and fallback, immutable-system precedence, Homebrew
discovery off `PATH`, self-updating tool discovery, ownership and elevation
rules, cleanup, phased
APT arguments, kept-back package parsing, failure isolation, summaries, quoted
paths, dry runs, and reboot notices. Every test replaces command discovery and
execution with shell functions, so no test can reach a real package manager.

CI also runs `update-everything.sh --dry-run` as an unprivileged user inside
digest-pinned containers of Debian stable, Ubuntu 24.04, Fedora, Rocky Linux 9,
openSUSE Tumbleweed, Arch Linux, Alpine, Void Linux, and Gentoo, and fails
unless each one detects its expected manager (`apt`, `dnf5`, `dnf`, `zypper`,
`pacman`, `apk`, `xbps`, or `emerge`) and exits 0. This verifies detection and
dry-run planning against genuine `/etc/os-release` files and binary locations;
`tests/container-dry-run.sh` runs the same check locally with Docker. NixOS,
rpm-ostree, transactional-update, Solus, Clear Linux, Slackware, and Mageia
have no container leg and are covered only by mocks.

CI does not run live package updates: the containers are offline during the
dry run and no mutating command is executed. No distribution has been verified
against a live update as part of the release process, so distribution-specific
update behavior still needs validation on disposable or backed-up installations.

See the [repository README](../README.md) for the full manager list, safety
boundaries, exit-code contract, and contribution instructions.
