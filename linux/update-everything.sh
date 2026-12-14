#!/usr/bin/env bash
# update-everything.sh
#
# Update the current Linux distribution using its native package manager,
# then update supported cross-distribution application managers.
#
# Supported native/system managers:
#   APT, DNF5, DNF, YUM, Zypper, transactional-update, Pacman, APK,
#   XBPS, Portage/emerge, eopkg, swupd, rpm-ostree, NixOS, Slackpkg,
#   and URPMI.
#
# Supported additional managers:
#   Snap, Flatpak, and Homebrew on Linux.
#
# Supported self-updating tools:
#   Composer, WP-CLI, Codex CLI, Claude Code, Flutter, Rust toolchains through
#   rustup, and Android SDK packages through sdkmanager.
#
# This script intentionally does not update project or language dependencies
# such as a project's Composer packages, npm project packages, pip
# environments, or Cargo projects.

set -uo pipefail
IFS=$'\n\t'

readonly SCRIPT_NAME="${0##*/}"
readonly SCRIPT_VERSION="2.1.1"
readonly SYSTEM_COMMAND_PATH="/run/current-system/sw/bin:/usr/sbin:/usr/bin:/sbin:/bin"

DO_CLEANUP=1
DO_ADDITIONAL_MANAGERS=1
DO_SELF_UPDATING_TOOLS=1
DO_SYSTEM_UPDATE=1
INCLUDE_PHASED_UPDATES=0
DRY_RUN=0

SYSTEM_MANAGER=""
DISTRO_NAME="Linux"
OS_ID=""
OS_ID_LIKE=""

PRIVILEGE_TOOL=""

# Install locations checked when a tool is not on PATH. Installers put tools on
# PATH only through the user's shell start-up files, so a run from cron, a
# systemd timer or a desktop launcher may not find them there. Assigned here
# rather than read from the environment; the tests point them elsewhere.
LINUXBREW_PREFIX="/home/linuxbrew/.linuxbrew"
LOCAL_PREFIX="/usr/local"
BREW_COMMAND="brew"
# The prefix of the Homebrew that find_homebrew chose, or empty when there is
# none. Only that Homebrew's files count as managed by Homebrew.
HOMEBREW_PREFIX_IN_USE=""

# The task that run_task is executing, and the signal that stopped the run, so
# that an interrupted run can still say what had finished.
CURRENT_TASK=""
INTERRUPTED_BY=""

SUCCEEDED=()
FAILED=()
SKIPPED=()
HELD_BACK=()
PLANNED=()

usage() {
    cat <<USAGE
Usage: $SCRIPT_NAME [options]

Update all available packages managed by the Linux distribution's native
package manager, followed by supported cross-distribution managers.

Options:
  --system-only            Update only the native system package manager.
  --skip-system-update     Update only Snap, Flatpak, Homebrew, and the
                           self-updating tools. Snap, system Flatpak, and a
                           root-owned Composer or WP-CLI still ask for sudo
                           or doas when they reach a step that needs it.
  --skip-self-updating-tools
                           Do not update Composer, WP-CLI, Codex CLI, Claude
                           Code, Flutter, Rust toolchains, or Android SDK
                           packages.
  --no-cleanup             Do not remove unused dependencies or cached packages.
  --include-phased-updates Install APT updates that are still being phased in.
                           Phasing is a distribution safety mechanism, so these
                           are held back and reported by default.
  --dry-run                Detect managers and print mutating commands without
                           running them.
  -h, --help               Show this help text.
  -v, --version            Show the script version.

Run this script as your normal user. It will request elevated privileges only
for commands that require them.

Exit status: 0 success, 1 an updater failed, 2 invalid or conflicting options
or an unsupported system, 130 or 143 interrupted by SIGINT or SIGTERM.
USAGE
}

info() {
    printf '[INFO] %s\n' "$*"
}

warn() {
    printf '[WARN] %s\n' "$*" >&2
}

error() {
    printf '[ERROR] %s\n' "$*" >&2
}

section() {
    printf '\n==> %s\n' "$*"
}

# The start-up banner: the Update Everything ring-and-tick logo as ASCII art,
# beside the name, version, tagline and a subtitle. The ring's four arcs are
# coloured light blue, blue, green and grey around a green tick. The art is
# pure ASCII, so it also prints in a locale that is not UTF-8, where the
# divider and separator fall back to ASCII as well. Terminals narrower than 72
# columns get a short form instead, and a subtitle too long for the terminal is
# shortened rather than wrapped. Colour is used only when standard output is a
# terminal, TERM is not "dumb", and NO_COLOR is unset.
readonly BANNER_MIN_COLUMNS=72
readonly BANNER_TEXT_COLUMN=45

banner_uses_color() {
    [[ -z "${NO_COLOR:-}" && -t 1 && "${TERM:-}" != "dumb" ]]
}

banner_locale_is_utf8() {
    case "${LC_ALL:-${LC_CTYPE:-${LANG:-}}}" in
        *UTF-8*|*utf-8*|*UTF8*|*utf8*) return 0 ;;
    esac
    return 1
}

terminal_columns() {
    local columns="${COLUMNS:-}" tput_path

    if [[ ! "$columns" =~ ^[0-9]+$ ]]; then
        columns=""
        if tput_path="$(find_system_command tput)"; then
            columns="$("$tput_path" cols 2>/dev/null)" || columns=""
        fi
    fi
    [[ "$columns" =~ ^[0-9]+$ ]] || columns=80
    printf '%s\n' "$columns"
}

# fit_banner_subtitle text room
# Print the text, shortened with "..." when it is longer than room columns.
# A room too small to hold anything useful leaves the text unchanged.
fit_banner_subtitle() {
    local text="$1" room="$2"

    if (( room >= 4 && ${#text} > room )); then
        text="${text:0:room-3}..."
    fi
    printf '%s\n' "$text"
}

# print_banner [subtitle part]...
# The parts are joined with a middle dot, or with a hyphen without UTF-8.
print_banner() {
    local BL="" B="" G="" S="" T="" D="" BOLD="" X=""
    local separator=' - ' divider='|' subtitle="" part bar columns room utf8=0

    if banner_uses_color; then
        if [[ "${COLORTERM:-}" == *truecolor* || "${COLORTERM:-}" == *24bit* ]]; then
            BL=$'\033[38;2;96;165;250m'
            B=$'\033[38;2;59;130;246m'
            G=$'\033[38;2;34;197;94m'
            S=$'\033[38;2;156;163;175m'
            T=$'\033[38;2;229;231;235m'
            D=$'\033[38;2;107;114;128m'
        else
            BL=$'\033[38;5;75m'
            B=$'\033[38;5;69m'
            G=$'\033[38;5;41m'
            S=$'\033[38;5;248m'
            T=$'\033[38;5;254m'
            D=$'\033[38;5;243m'
        fi
        BOLD=$'\033[1m'
        X=$'\033[0m'
    fi

    if banner_locale_is_utf8; then
        utf8=1
        separator=' · '
        divider='│'
    fi
    for part in "$@"; do
        [[ -n "$part" ]] || continue
        if [[ -n "$subtitle" ]]; then
            subtitle="$subtitle$separator$part"
        else
            subtitle="$part"
        fi
    done

    # Each form indents the subtitle differently. Leave the last column free,
    # so that the subtitle line never wraps.
    columns="$(terminal_columns)"
    if (( columns < BANNER_MIN_COLUMNS )); then
        if (( utf8 )); then
            subtitle="$(fit_banner_subtitle "$subtitle" $(( columns - 3 )))"
            printf '%s●%s %s%sUpdate Everything%s %s%s%s\n' "$G" "$X" "$BOLD" "$G" "$X" "$D" "$SCRIPT_VERSION" "$X"
            printf '  %sEverything, carefully.%s\n' "$T" "$X"
            [[ -z "$subtitle" ]] || printf '  %s%s%s\n' "$D" "$subtitle" "$X"
        else
            subtitle="$(fit_banner_subtitle "$subtitle" $(( columns - 6 )))"
            printf '%s[ok]%s %s%sUpdate Everything%s %s%s%s - Everything, carefully.\n' \
                "$G" "$X" "$BOLD" "$G" "$X" "$D" "$SCRIPT_VERSION" "$X"
            [[ -z "$subtitle" ]] || printf '     %s%s%s\n' "$D" "$subtitle" "$X"
        fi
        printf '\n'
        return 0
    fi

    room=$(( columns - BANNER_TEXT_COLUMN - 1 ))
    subtitle="$(fit_banner_subtitle "$subtitle" "$room")"

    bar="${D}${divider}${X}"
    printf '%s\n' \
        "                  ${BL}%${X}" \
        "           ${BL}@@@@@@@@${X}  ${B}@@@@@@@%${X}" \
        "        ${BL}@@@@@@@@@@@${X}  ${B}@%%%%@@@@@#${X}" \
        "      ${BL}@@@@@@@@@@@@@%${X} ${B}@@@@@@%%%@@@@${X}" \
        "     ${BL}@@@@@@@@@@${X}          ${B}@@@@@%%@@@${X}" \
        "    ${BL}@@@@@@@@${X}                ${B}@@@@@@@+${X}" \
        "  ${G}@@${X}   ${BL}=@@${X}                    ${B}@@${X}    ${S}@@${X}" \
        "  ${G}@@@@@@${X}                  ${G}@@${X}    ${S}@@@@@@${X}" \
        " ${G}@@%%%@@${X}                ${G}@@@@@${X}   ${S}@@@@@@@${X}" \
        " ${G}@%%%%@@${X}              ${G}@@@%@@%${X}   ${S}:@@@@@@${X}    ${bar} ${BOLD}${G}Update Everything${X} ${D}${SCRIPT_VERSION}${X}" \
        " ${G}@%%%%@${X}    ${G}@@@@${X}     ${G}*@@%@@@${X}      ${S}@@@@@@${X}    ${bar} ${T}Everything, carefully.${X}" \
        " ${G}@%%%%@${X}    ${G}@@@@@@${X}  ${G}@@@@@@${X}        ${S}@@@@@@${X}    ${bar} ${D}${subtitle}${X}" \
        " ${G}@%%%%@@${X}    ${G}@@@%@@@@@@@${X}          ${S}@@@@@@${X}" \
        " ${G}@@%%%@@${X}      ${G}@@@%%@@@${X}          ${S}@@@@@@@${X}" \
        "  ${G}@@%%%@@${X}       ${G}@@@@${X}           ${S}@@@@@@@${X}" \
        "  ${G}@@@%%%@@${X}                    ${S}@@@@@@@@${X}" \
        "   ${G}@@@%%%@@@${X}                ${S}@@@@@@@@@${X}" \
        "     ${G}@@%%%%@@@@${X}          ${S}@@@@@@@@@@${X}" \
        "      ${G}@@@@%%%%@@@@@@${X}${S}=@@@@@@@@@@@@@${X}" \
        "        ${G}@@@@@%%%%%@${X}  ${S}@@@@@@@@@@@${X}" \
        "           ${G}@@@@@@@@${X}  ${S}@@@@@@@@${X}" \
        "                  ${G}@${X}  ${S}@${X}" \
        ""
}

have_command() {
    command -v "$1" >/dev/null 2>&1
}

find_system_command() {
    PATH="$SYSTEM_COMMAND_PATH" command -v "$1" 2>/dev/null
}

have_system_command() {
    find_system_command "$1" >/dev/null
}

# Run a read-only system command from a trusted location, without elevation.
run_system_command() {
    local command_path
    command_path="$(find_system_command "$1")"
    if [[ -z "$command_path" ]]; then
        return 127
    fi
    shift
    "$command_path" "$@"
}

is_root() {
    (( EUID == 0 ))
}

print_command() {
    local argument

    printf '[DRY-RUN]'
    for argument in "$@"; do
        printf ' %q' "$argument"
    done
    printf '\n'
}

run_command() {
    if (( DRY_RUN )); then
        print_command "$@"
        return 0
    fi

    "$@"
}

# Homebrew 7 asks before it upgrades unless HOMEBREW_NO_ASK is set, which
# earlier releases ignore. A run that starts unattended has nobody to answer.
run_brew_command() {
    if (( DO_CLEANUP )); then
        run_command env HOMEBREW_NO_ASK=1 "$BREW_COMMAND" "$@"
    else
        run_command env HOMEBREW_NO_ASK=1 HOMEBREW_NO_INSTALL_CLEANUP=1 "$BREW_COMMAND" "$@"
    fi
}

load_os_release() {
    if [[ -r /etc/os-release ]]; then
        # /etc/os-release is a system-owned shell-compatible data file.
        set +u
        # shellcheck disable=SC1091
        . /etc/os-release
        set -u

        DISTRO_NAME="${PRETTY_NAME:-${NAME:-Linux}}"
        OS_ID="${ID:-}"
        OS_ID_LIKE="${ID_LIKE:-}"
    fi
}

select_privilege_tool() {
    if is_root; then
        PRIVILEGE_TOOL=""
    elif PRIVILEGE_TOOL="$(find_system_command sudo)" && [[ -n "$PRIVILEGE_TOOL" ]]; then
        :
    elif PRIVILEGE_TOOL="$(find_system_command doas)" && [[ -n "$PRIVILEGE_TOOL" ]]; then
        :
    else
        PRIVILEGE_TOOL="unavailable"
    fi
}

as_root() {
    local command_name="$1"
    local command_path
    shift

    if [[ "$command_name" == */* ]]; then
        command_path="$command_name"
    else
        command_path="$(find_system_command "$command_name")"
    fi

    if [[ -z "$command_path" ]]; then
        error "Required system command is not installed in a trusted location: $command_name"
        return 127
    fi

    if (( DRY_RUN )); then
        if is_root; then
            print_command "$command_path" "$@"
        elif [[ "$PRIVILEGE_TOOL" == */sudo || "$PRIVILEGE_TOOL" == */doas ]]; then
            print_command "$PRIVILEGE_TOOL" "$command_path" "$@"
        else
            print_command "<administrator>" "$command_path" "$@"
        fi
    elif is_root; then
        "$command_path" "$@"
    elif [[ "$PRIVILEGE_TOOL" == */sudo || "$PRIVILEGE_TOOL" == */doas ]]; then
        "$PRIVILEGE_TOOL" "$command_path" "$@"
    else
        error "This operation requires root privileges, but neither sudo nor doas is installed."
        return 127
    fi
}

validate_privileges() {
    if (( DRY_RUN )); then
        return 0
    fi

    if is_root; then
        return 0
    fi

    case "$PRIVILEGE_TOOL" in
        */sudo)
            info "Requesting administrator privileges..."
            "$PRIVILEGE_TOOL" -v
            ;;
        */doas)
            info "Requesting administrator privileges..."
            "$PRIVILEGE_TOOL" "$(find_system_command true)"
            ;;
        *)
            error "Administrator privileges are required, but neither sudo nor doas is available."
            return 1
            ;;
    esac
}

run_task() {
    local label="$1"
    shift

    section "$label"
    CURRENT_TASK="$label"

    if "$@"; then
        if (( DRY_RUN )); then
            PLANNED+=("$label")
            info "$label was planned; no changes were made."
        else
            SUCCEEDED+=("$label")
            info "$label completed."
        fi
    else
        local status=$?
        FAILED+=("$label (exit $status)")
        error "$label failed with exit status $status. Continuing with the remaining managers."
    fi
    CURRENT_TASK=""

    # A failed manager should not prevent unrelated managers from being tried.
    return 0
}

family_contains() {
    local needle="$1"
    local family=" ${OS_ID} ${OS_ID_LIKE} "
    [[ "$family" == *" $needle "* ]]
}

is_ostree_system() {
    [[ -e /run/ostree-booted ]]
}

is_nixos_system() {
    [[ -e /etc/NIXOS ]]
}

is_transactional_system() {
    [[ -r /etc/transactional-update.conf || -d /var/lib/transactional-update ]]
}

detect_system_manager() {
    # Immutable/image-based systems must be detected before their underlying
    # package tooling, which may also be installed but is not the host updater.
    if is_ostree_system && have_system_command rpm-ostree; then
        SYSTEM_MANAGER="rpm-ostree"
        return 0
    fi

    if is_nixos_system && have_system_command nixos-rebuild; then
        SYSTEM_MANAGER="nixos"
        return 0
    fi

    if have_system_command transactional-update && is_transactional_system; then
        SYSTEM_MANAGER="transactional-update"
        return 0
    fi

    # Prefer the package manager associated with the detected distribution.
    if family_contains debian || family_contains ubuntu; then
        have_system_command apt-get && SYSTEM_MANAGER="apt"
    elif family_contains fedora || family_contains rhel || family_contains centos; then
        if have_system_command dnf5; then
            SYSTEM_MANAGER="dnf5"
        elif have_system_command dnf; then
            SYSTEM_MANAGER="dnf"
        elif have_system_command yum; then
            SYSTEM_MANAGER="yum"
        fi
    elif family_contains suse || family_contains opensuse; then
        have_system_command zypper && SYSTEM_MANAGER="zypper"
    elif family_contains arch || family_contains manjaro; then
        have_system_command pacman && SYSTEM_MANAGER="pacman"
    elif family_contains alpine; then
        have_system_command apk && SYSTEM_MANAGER="apk"
    elif family_contains void; then
        have_system_command xbps-install && SYSTEM_MANAGER="xbps"
    elif family_contains gentoo; then
        have_system_command emerge && SYSTEM_MANAGER="emerge"
    elif family_contains solus; then
        have_system_command eopkg && SYSTEM_MANAGER="eopkg"
    elif family_contains clear-linux-os || family_contains clearlinux; then
        have_system_command swupd && SYSTEM_MANAGER="swupd"
    elif family_contains slackware; then
        have_system_command slackpkg && SYSTEM_MANAGER="slackpkg"
    elif family_contains mageia || family_contains mandriva; then
        have_system_command urpmi && SYSTEM_MANAGER="urpmi"
    fi

    [[ -n "$SYSTEM_MANAGER" ]] && return 0

    # Fallback for derivatives with incomplete or unusual os-release metadata.
    local candidate
    for candidate in apt-get dnf5 dnf yum zypper pacman apk xbps-install emerge eopkg swupd slackpkg urpmi; do
        if have_system_command "$candidate"; then
            case "$candidate" in
                apt-get)      SYSTEM_MANAGER="apt" ;;
                xbps-install) SYSTEM_MANAGER="xbps" ;;
                *)            SYSTEM_MANAGER="$candidate" ;;
            esac
            return 0
        fi
    done

    return 1
}

apt_phased_option() {
    if (( INCLUDE_PHASED_UPDATES )); then
        printf 'APT::Get::Always-Include-Phased-Updates=true'
    else
        printf 'APT::Get::Always-Include-Phased-Updates=false'
    fi
}

# List the packages APT will refuse to upgrade, most often because Ubuntu is
# still phasing them in. `-s` is a simulation and needs no privileges, so this
# neither changes the system nor triggers a second authentication prompt.
apt_kept_back_packages() {
    LC_ALL=C run_system_command apt-get -s \
        -o "$(apt_phased_option)" upgrade --with-new-pkgs 2>/dev/null |
    awk '
        /^The following packages have been kept back:/ { collecting = 1; next }
        collecting {
            if ($0 ~ /^[[:space:]]/) {
                for (field = 1; field <= NF; field++) { print $field }
                next
            }
            collecting = 0
        }
    '
}

record_apt_kept_back_packages() {
    local package reason
    local kept_back=""

    kept_back="$(apt_kept_back_packages)"
    [[ -n "$kept_back" ]] || return 0

    if (( INCLUDE_PHASED_UPDATES )); then
        reason="APT kept it back; a phased rollout is not the cause because --include-phased-updates was given"
    else
        reason="APT kept it back, which is usually a phased rollout; --include-phased-updates installs it anyway"
    fi

    while IFS= read -r package; do
        [[ -n "$package" ]] || continue
        warn "Holding back \"$package\": $reason."
        HELD_BACK+=("APT package: $package ($reason)")
    done <<EOF
$kept_back
EOF
}

update_apt() {
    as_root apt-get update || return 1

    record_apt_kept_back_packages

    as_root env PATH="$SYSTEM_COMMAND_PATH" DEBIAN_FRONTEND=noninteractive apt-get \
        -o "$(apt_phased_option)" \
        upgrade --with-new-pkgs -y || return 1

    if (( DO_CLEANUP )); then
        as_root env PATH="$SYSTEM_COMMAND_PATH" DEBIAN_FRONTEND=noninteractive apt-get autoremove -y &&
        as_root apt-get clean
    fi
}

update_dnf5() {
    if (( DO_CLEANUP )); then
        as_root dnf5 clean all || return 1
    fi

    as_root dnf5 --refresh upgrade -y || return 1

    if (( DO_CLEANUP )); then
        as_root dnf5 autoremove -y
    fi
}

update_dnf() {
    if (( DO_CLEANUP )); then
        as_root dnf clean all || return 1
    fi

    as_root dnf upgrade --refresh -y || return 1

    if (( DO_CLEANUP )); then
        as_root dnf autoremove -y
    fi
}

update_yum() {
    if (( DO_CLEANUP )); then
        as_root yum clean all || return 1
    fi

    as_root yum update -y
}

update_zypper() {
    if (( DO_CLEANUP )); then
        as_root zypper --non-interactive clean --all || return 1
    fi

    as_root zypper --non-interactive refresh &&
    as_root zypper --non-interactive --auto-agree-with-licenses update
}

update_transactional() {
    as_root transactional-update up
}

update_pacman() {
    as_root pacman -Syu --noconfirm
}

update_apk() {
    as_root apk update &&
    as_root apk upgrade
}

update_xbps() {
    # Void recommends a second pass when XBPS itself was updated in the first.
    as_root xbps-install -Suy &&
    as_root xbps-install -Suy
}

update_emerge() {
    as_root emerge --sync &&
    as_root emerge --update --deep --newuse --with-bdeps=y @world
}

update_eopkg() {
    as_root eopkg update-repo &&
    as_root eopkg upgrade -y
}

update_swupd() {
    as_root swupd update
}

update_rpm_ostree() {
    as_root rpm-ostree upgrade
}

update_nixos() {
    if [[ -f /etc/nixos/flake.nix ]] && have_system_command nix; then
        as_root nix flake update --flake /etc/nixos &&
        as_root nixos-rebuild switch --flake /etc/nixos
    else
        as_root nixos-rebuild switch --upgrade
    fi
}

update_slackpkg() {
    # Batch mode avoids the dialog-based package selection interface.
    as_root slackpkg -batch=on -default_answer=y update &&
    as_root slackpkg -batch=on -default_answer=y upgrade-all
}

update_urpmi() {
    as_root urpmi --auto-update --auto
}

update_system_packages() {
    case "$SYSTEM_MANAGER" in
        apt)                  update_apt ;;
        dnf5)                 update_dnf5 ;;
        dnf)                  update_dnf ;;
        yum)                  update_yum ;;
        zypper)               update_zypper ;;
        transactional-update) update_transactional ;;
        pacman)               update_pacman ;;
        apk)                  update_apk ;;
        xbps)                 update_xbps ;;
        emerge)               update_emerge ;;
        eopkg)                update_eopkg ;;
        swupd)                update_swupd ;;
        rpm-ostree)           update_rpm_ostree ;;
        nixos)                update_nixos ;;
        slackpkg)             update_slackpkg ;;
        urpmi)                update_urpmi ;;
        *)
            error "Internal error: unsupported manager '$SYSTEM_MANAGER'."
            return 1
            ;;
    esac
}

update_snap() {
    as_root snap refresh
}

update_flatpak() {
    local found=0
    local status=0
    local user_remotes system_remotes

    if ! user_remotes="$(flatpak remote-list --user --columns=name 2>&1)"; then
        printf '%s\n' "$user_remotes" >&2
        error "Unable to inspect the Flatpak user installation."
        status=1
    elif [[ -n "$user_remotes" ]]; then
        found=1
        run_command flatpak update --user -y || status=1
        if (( DO_CLEANUP )); then
            run_command flatpak uninstall --user --unused -y || status=1
        fi
    fi

    if ! system_remotes="$(flatpak remote-list --system --columns=name 2>&1)"; then
        printf '%s\n' "$system_remotes" >&2
        error "Unable to inspect the Flatpak system installation."
        status=1
    elif [[ -n "$system_remotes" ]]; then
        found=1
        as_root flatpak update --system -y || status=1
        if (( DO_CLEANUP )); then
            as_root flatpak uninstall --system --unused -y || status=1
        fi
    fi

    if (( ! found )); then
        info "Flatpak is installed, but no user or system remotes are configured."
    fi

    return "$status"
}

# set_homebrew_prefix_in_use brew-path
# The Homebrew prefix is the directory above bin/brew, where an Intel or Linux
# installation links bin/brew to <prefix>/Homebrew/bin/brew.
set_homebrew_prefix_in_use() {
    local resolved

    resolved="$(resolve_path "$1")" || resolved="$1"
    case "$resolved" in
        */Homebrew/bin/brew) HOMEBREW_PREFIX_IN_USE="${resolved%/Homebrew/bin/brew}" ;;
        */bin/brew)          HOMEBREW_PREFIX_IN_USE="${resolved%/bin/brew}" ;;
        *)                   HOMEBREW_PREFIX_IN_USE="" ;;
    esac
}

# The resolved path belongs to the Homebrew this script runs. In /usr/local,
# which Homebrew shares with other software, only its own directories count.
# A second, unused Homebrew's files therefore count as unmanaged.
homebrew_owns() {
    local prefix="$HOMEBREW_PREFIX_IN_USE"

    [[ -n "$prefix" ]] || return 1
    if [[ "$prefix" == "$LOCAL_PREFIX" ]]; then
        case "$1" in
            "$prefix"/Cellar/*|"$prefix"/Caskroom/*|"$prefix"/Homebrew/*) return 0 ;;
        esac
        return 1
    fi
    [[ "$1" == "$prefix"/* ]]
}

# Find Homebrew on PATH, or else at its shared prefix or the older per-user
# ~/.linuxbrew prefix, and set BREW_COMMAND. brew sets up its own environment
# when run by its full path, so its shellenv is not needed. The script never
# runs as root, so a brew found here runs with the caller's own rights.
find_homebrew() {
    local candidate

    local on_path

    HOMEBREW_PREFIX_IN_USE=""
    if have_command brew; then
        BREW_COMMAND="brew"
        if on_path="$(lookup_on_path brew)"; then
            set_homebrew_prefix_in_use "$on_path"
        fi
        return 0
    fi

    # Without a HOME there is no per-user prefix to check.
    for candidate in "$LINUXBREW_PREFIX/bin/brew" "${HOME:+$HOME/.linuxbrew/bin/brew}"; do
        if [[ -n "$candidate" && -f "$candidate" && -x "$candidate" ]]; then
            BREW_COMMAND="$candidate"
            set_homebrew_prefix_in_use "$candidate"
            info "Homebrew is not on PATH; using $candidate."
            return 0
        fi
    done

    return 1
}

update_homebrew() {
    if is_root; then
        error "Homebrew must not be run as root. Run $SCRIPT_NAME as your normal user instead of with sudo."
        return 1
    fi

    run_brew_command update &&
    run_brew_command upgrade || return 1

    if (( DO_CLEANUP )); then
        run_brew_command cleanup
    fi
}

# Self-updating tools: Composer, WP-CLI, Codex CLI, Claude Code, rustup and
# Flutter, then the Android SDK. Each is looked
# for on PATH and then at its usual install locations, because a run from cron,
# a scheduler or a desktop launcher may not have a login shell's PATH. A copy
# installed through a package manager is left to that manager. Any other copy
# updates itself: as the caller when the caller can write the file and its
# directory, or, for Composer and WP-CLI only, through sudo or doas when root
# owns the file and every directory above it and the caller can write none. A copy that is neither is
# reported as failed, never run with administrator rights.

# Print the absolute path of a command on PATH. Kept apart from have_command
# so that the tests can stop it from finding the real tools.
lookup_on_path() {
    local found

    found="$(command -v "$1" 2>/dev/null)" || return 1
    [[ "$found" == /* ]] || return 1
    printf '%s\n' "$found"
}

# find_tool name candidate...
# Print the command's path on PATH, or else the first candidate that is an
# executable file. Empty candidates are ignored.
find_tool() {
    local name="$1"
    local candidate
    shift

    if lookup_on_path "$name"; then
        return 0
    fi

    for candidate in "$@"; do
        if [[ -n "$candidate" && -f "$candidate" && -x "$candidate" ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done

    return 1
}

# Print an absolute path with every symbolic link followed, without
# readlink -f, which older macOS releases do not have.
resolve_path() {
    local path="$1"
    local target directory
    local links=0

    while [[ -L "$path" ]]; do
        links=$((links + 1))
        (( links <= 40 )) || return 1
        target="$(run_system_command readlink "$path")" || return 1
        case "$target" in
            /*) path="$target" ;;
            *)  path="${path%/*}/$target" ;;
        esac
    done

    directory="$(cd -P "${path%/*}/" 2>/dev/null && pwd)" || return 1
    printf '%s/%s\n' "${directory%/}" "${path##*/}"
}

# Print the path and each link target on the way to the file, with "." and
# ".." removed but no link followed, so that a tool can be attributed to a
# package manager whose directory any step passes through. A Homebrew cask, for
# one, links into its Caskroom, which may itself link to the files elsewhere.
path_and_link_targets() {
    local path="$1"
    local target directory
    local links=0

    while :; do
        directory="$(cd -L "${path%/*}/" 2>/dev/null && pwd -L)" || return 0
        path="${directory%/}/${path##*/}"
        printf '%s\n' "$path"
        [[ -L "$path" ]] || return 0
        links=$((links + 1))
        (( links <= 40 )) || return 0
        target="$(run_system_command readlink "$path")" || return 0
        case "$target" in
            /*) path="$target" ;;
            *)  path="${path%/*}/$target" ;;
        esac
    done
}

# tool_package_manager_along path resolved-path
# Print the first package manager that owns a step of the link chain or the
# resolved file.
tool_package_manager_along() {
    local step

    while IFS= read -r step; do
        [[ -n "$step" ]] || continue
        if tool_package_manager "$step"; then
            return 0
        fi
    done <<EOF_STEPS
$(path_and_link_targets "$1")
$2
EOF_STEPS
    return 1
}

# The caller can replace the file in place.
tool_is_writable() {
    local directory="${1%/*}"

    [[ -w "$1" && -w "${directory:-/}" ]]
}

owned_by_root_and_not_world_writable() {
    [[ -n "$(run_system_command find "$1" -maxdepth 0 -user 0 ! -perm -0002 -print 2>/dev/null)" ]]
}

# Root owns the resolved path and every directory above it, and the caller
# can write none of them. Checking the whole chain matters: a root-owned file
# under a directory the caller can rename could be swapped out, with its whole
# subtree, before it runs with administrator rights.
root_controls_path() {
    local path="$1"

    while :; do
        if [[ -w "$path" ]] || ! owned_by_root_and_not_world_writable "$path"; then
            return 1
        fi
        [[ "$path" == / ]] && return 0
        path="${path%/*}"
        path="${path:-/}"
    done
}

# Running the file with administrator rights runs nothing the caller could
# have changed.
tool_is_root_owned() {
    root_controls_path "$1"
}

# report_unupdatable_tool label path [elevate]
report_unupdatable_tool() {
    local label="$1"
    local path="$2"
    local directory="${2%/*}"

    directory="${directory:-/}"
    if [[ "${3:-}" != elevate ]]; then
        error "$label at $path was not updated: you cannot write to it and its directory, and it is never run with administrator rights."
    elif root_controls_path "$directory"; then
        error "$label at $path was not updated: you cannot replace it, and it is not owned by root with only root able to write it, so it is not run with administrator rights either. To let this script update it through sudo, run: sudo chown 0:0 $path && sudo chmod go-w $path"
    else
        error "$label at $path was not updated: you cannot write to it and its directory, and they are not both owned by root, so it is not run with administrator rights either."
    fi
}

# The trusted system PATH has to provide PHP for an elevated PHP tool, so that
# administrator rights never reach a PHP the caller could have changed.
require_system_php() {
    if ! have_system_command php; then
        error "$1 needs administrator rights to update, but no PHP is installed in a trusted system directory to run it with."
        return 1
    fi
}

# update_composer path resolved-path
update_composer() {
    if tool_is_writable "$2"; then
        run_command "$1" self-update --no-interaction
    elif tool_is_root_owned "$2"; then
        require_system_php Composer || return 1
        as_root env PATH="$SYSTEM_COMMAND_PATH" COMPOSER_ALLOW_SUPERUSER=1 \
            "$2" self-update --no-interaction
    else
        report_unupdatable_tool Composer "$2" elevate
        return 1
    fi
}

# WP-CLI checks a release it has downloaded by running it with PHP_BINARY, the
# PHP executable itself, in an empty environment. That PHP gets none of the
# options, environment or php.ini that the php running wp may depend on: when
# that php is a wrapper that loads its extensions with -n and -d options, as a
# PHP unpacked into the home directory may be, the check runs a PHP without
# Phar and reports every release as broken. Succeed when that is so, judged by
# starting the executable the same way, and fail when the check can work or
# the php cannot be asked.
wp_cli_release_check_is_broken() {
    local php answer

    php="$(lookup_on_path php)" || return 1
    # shellcheck disable=SC2016 # PHP code, expanded by PHP.
    answer="$("$php" -r '
        $null = array(1 => array("file", "/dev/null", "w"), 2 => array("file", "/dev/null", "w"));
        $check = proc_open(escapeshellarg(PHP_BINARY) . " -r " . escapeshellarg("exit(class_exists(\"Phar\") ? 0 : 3);"), $null, $pipes, null, array());
        echo ($check !== false && proc_close($check) === 0) ? "works" : "broken";
    ' 2>/dev/null)" || return 1
    [[ "$answer" == broken ]]
}

# install_wp_cli_release path resolved-path
# Do what `wp cli update --yes` does, checking the download with the php that
# runs wp instead: install the newest release `wp cli check-update` offers,
# from WP-CLI's GitHub releases only, once its published SHA-512 hash matches
# and it reports its version. Only the PHAR that wp reports running is
# replaced, so a launcher script that runs a PHAR elsewhere is never
# overwritten. The file is replaced in place, keeping its mode.
install_wp_cli_release() {
    local tool="$1"
    local target="$2"
    local url version download staged php phar status
    local release_pattern='^https://github\.com/wp-cli/wp-cli/releases/download/v([0-9]+(\.[0-9]+)*)/wp-cli-[0-9.]+\.phar$'

    php="$(lookup_on_path php)" || return 1
    if ! have_system_command curl; then
        error "WP-CLI was not updated: its release has to be downloaded with curl, which is not installed in a trusted system directory."
        return 1
    fi

    phar="$("$tool" --info < /dev/null 2>/dev/null)" || return 1
    phar="$(printf '%s\n' "$phar" | sed -n 's|^WP_CLI phar path:[[:space:]]*phar://||p')"
    if [[ -z "$phar" ]] || [[ "$(resolve_path "$phar")" != "$(resolve_path "$target")" ]]; then
        error "WP-CLI at $target was not updated: it is not the PHAR that wp reports running${phar:+ ($phar)}, so it is left as it is."
        return 1
    fi

    url="$("$tool" cli check-update --field=package_url < /dev/null)" || return 1
    url="${url%%$'\n'*}"
    if [[ ! "$url" =~ $release_pattern ]]; then
        if [[ "$url" == *"latest version"* ]]; then
            printf '%s\n' "$url"
            return 0
        fi
        error "WP-CLI offered an update from an unexpected address, which was not downloaded: $url"
        return 1
    fi
    version="${BASH_REMATCH[1]}"

    download="$(run_system_command mktemp "${target%/*}/.wp-cli-$version.XXXXXX")" || return 1
    if ! staged="$(run_system_command mktemp "${target%/*}/.wp-cli-$version.XXXXXX")"; then
        run_system_command rm -f "$download"
        return 1
    fi
    install_downloaded_wp_cli "$php" "$url" "$download" "$staged" "$target" "$version"
    status=$?
    run_system_command rm -f "$download" "$staged"
    (( status == 0 )) || return "$status"
    printf 'Success: Updated WP-CLI to %s.\n' "$version"
}

# install_downloaded_wp_cli php url download staged target version
# The release is copied over a copy of the target, which keeps the target's
# mode on any system, and that copy is moved over the target.
install_downloaded_wp_cli() {
    local php="$1"
    local url="$2"
    local download="$3"
    local staged="$4"
    local target="$5"
    local version="$6"
    local expected actual report status

    printf 'Downloading from %s...\n' "$url"
    expected="$(run_system_command curl -fsSL --proto '=https' "$url.sha512")" || return 1
    expected="${expected%%[[:space:]]*}"
    run_system_command curl -fsSL --proto '=https' -o "$download" "$url" || return 1
    actual="$(run_system_command sha512sum "$download")" || return 1
    actual="${actual%%[[:space:]]*}"
    if [[ ! "$expected" =~ ^[0-9a-f]{128}$ || "$actual" != "$expected" ]]; then
        error "The WP-CLI $version download does not match its published SHA-512 hash, so it was not installed."
        return 1
    fi
    printf 'sha512 hash verified: %s\n' "$actual"

    report="$("$php" "$download" --info < /dev/null 2>&1)"
    status=$?
    if (( status != 0 )) || [[ "$report" != *"WP-CLI version:"*"$version"* ]]; then
        printf '%s\n' "$report" >&2
        error "The downloaded WP-CLI $version did not run with $php, so it was not installed."
        return 1
    fi
    printf 'New version works. Proceeding to replace.\n'

    run_system_command cp -p "$target" "$staged" &&
        run_system_command cp "$download" "$staged" &&
        run_system_command mv -f "$staged" "$target"
}

# run_wp_cli_update path resolved-path
run_wp_cli_update() {
    if ! wp_cli_release_check_is_broken; then
        run_command "$1" cli update --yes
        return
    fi

    info "WP-CLI checks new releases with the PHP executable alone, which cannot run them here because the php that runs wp loads Phar itself; checking the release with that php instead."
    if (( DRY_RUN )); then
        print_command "$1" cli check-update --field=package_url
        return 0
    fi
    install_wp_cli_release "$1" "$2"
}

# update_wp_cli path resolved-path
update_wp_cli() {
    if tool_is_writable "$2"; then
        run_wp_cli_update "$1" "$2"
    elif tool_is_root_owned "$2"; then
        require_system_php WP-CLI || return 1
        as_root env PATH="$SYSTEM_COMMAND_PATH" "$2" cli update --yes --allow-root
    else
        report_unupdatable_tool WP-CLI "$2" elevate
        return 1
    fi
}

# update_codex path resolved-path
# Standard input is closed so that a question cannot stall the run.
update_codex() {
    if ! tool_is_writable "$2"; then
        report_unupdatable_tool "Codex CLI" "$2"
        return 1
    fi

    run_command "$1" update < /dev/null
}

# update_flutter path resolved-path
update_flutter() {
    if ! tool_is_writable "$2"; then
        report_unupdatable_tool Flutter "$2"
        return 1
    fi

    run_command "$1" upgrade < /dev/null
}

# update_claude_code path resolved-path
update_claude_code() {
    if ! tool_is_writable "$2"; then
        report_unupdatable_tool "Claude Code" "$2"
        return 1
    fi

    run_command "$1" update < /dev/null
}

# update_rustup path resolved-path [package-manager]
# The toolchains live in the caller's own RUSTUP_HOME, so they are updated even
# when a package manager installed rustup, which then leaves rustup's own
# update to that manager, as it does when the caller cannot write rustup.
update_rustup() {
    if [[ -n "${3:-}" ]] || ! tool_is_writable "$2"; then
        run_command "$1" update --no-self-update < /dev/null
    else
        run_command "$1" update < /dev/null
    fi
}

# run_found_tool policy label command update-function candidate...
# A tool a package manager installed is skipped when policy is "skip-managed",
# and is passed to the update function along with that manager's name when
# policy is "include-managed".
run_found_tool() {
    local policy="$1"
    local label="$2"
    local name="$3"
    local update_function="$4"
    local tool resolved manager
    shift 4

    if ! tool="$(find_tool "$name" "$@")"; then
        SKIPPED+=("$label")
        return 0
    fi

    resolved="$(resolve_path "$tool")" || resolved="$tool"
    if manager="$(tool_package_manager_along "$tool" "$resolved")"; then
        if [[ "$policy" != include-managed ]]; then
            SKIPPED+=("$label (installed with $manager, which updates it)")
            return 0
        fi
        run_task "$label" "$update_function" "$tool" "$resolved" "$manager"
        return 0
    fi

    run_task "$label" "$update_function" "$tool" "$resolved"
}

# run_self_updating_tool label command update-function candidate...
run_self_updating_tool() {
    run_found_tool skip-managed "$@"
}

# The Android SDK's packages (build-tools, platform-tools, the NDK and so on)
# are installed by sdkmanager into an SDK directory, which no package manager
# updates even when one installed sdkmanager itself.

# update_android_sdk sdkmanager sdk-directory
update_android_sdk() {
    if [[ ! -w "$2" ]]; then
        error "The Android SDK at $2 was not updated: you cannot write to it, and it is never updated with administrator rights."
        return 1
    fi

    # With standard input closed, sdkmanager declines a new licence rather than
    # accepting it unseen; `sdkmanager --licenses` reviews and accepts them.
    run_command "$1" "--sdk_root=$2" --update < /dev/null
}

report_missing_sdkmanager() {
    error "The Android SDK at $1 was not updated: no sdkmanager was found, in the SDK's cmdline-tools/latest/bin or on PATH."
    return 1
}

# run_android_sdk_updates sdk-directory...
# Each distinct SDK directory that holds installed packages is updated with
# its own sdkmanager where it has one, and otherwise with the one on PATH.
run_android_sdk_updates() {
    local directory resolved sdkmanager
    local seen="|"

    for directory in "$@"; do
        [[ -n "$directory" && -d "$directory" ]] || continue
        if [[ ! -d "$directory/platform-tools" && ! -d "$directory/build-tools" &&
              ! -d "$directory/platforms" && ! -d "$directory/ndk" ]]; then
            continue
        fi
        resolved="$(cd -P "$directory" 2>/dev/null && pwd)" || continue
        case "$seen" in
            *"|$resolved|"*) continue ;;
        esac
        seen="$seen$resolved|"

        if [[ -f "$resolved/cmdline-tools/latest/bin/sdkmanager" && -x "$resolved/cmdline-tools/latest/bin/sdkmanager" ]]; then
            sdkmanager="$resolved/cmdline-tools/latest/bin/sdkmanager"
        elif ! sdkmanager="$(lookup_on_path sdkmanager)"; then
            run_task "Android SDK packages ($resolved)" report_missing_sdkmanager "$resolved"
            continue
        fi
        run_task "Android SDK packages ($resolved)" update_android_sdk "$sdkmanager" "$resolved"
    done

    if [[ "$seen" == "|" ]]; then
        SKIPPED+=("Android SDK packages")
    fi
}

# Print the package manager that installed a resolved path, if any.
tool_package_manager() {
    if homebrew_owns "$1"; then
        printf 'Homebrew\n'
        return 0
    fi

    case "$1" in
        /snap/*|/var/lib/snapd/*)           printf 'Snap\n' ;;
        /var/lib/flatpak/*)                 printf 'Flatpak\n' ;;
        /nix/*)                             printf 'Nix\n' ;;
        # npm installs and /usr/local belong to no system package manager.
        */node_modules/*|"$LOCAL_PREFIX"/*) return 1 ;;
        /usr/*|/bin/*|/sbin/*|/lib/*|/lib64/*)
            printf 'the system package manager\n' ;;
        *)                                  return 1 ;;
    esac
}

run_self_updating_tools() {
    run_self_updating_tool "Composer" composer update_composer \
        "$LOCAL_PREFIX/bin/composer" "${HOME:+$HOME/.local/bin/composer}" "${HOME:+$HOME/bin/composer}"
    run_self_updating_tool "WP-CLI" wp update_wp_cli \
        "$LOCAL_PREFIX/bin/wp" "${HOME:+$HOME/.local/bin/wp}" "${HOME:+$HOME/bin/wp}"
    run_self_updating_tool "Codex CLI" codex update_codex \
        "${HOME:+$HOME/.local/bin/codex}" "$LOCAL_PREFIX/bin/codex"
    run_self_updating_tool "Claude Code" claude update_claude_code \
        "${HOME:+$HOME/.local/bin/claude}"
    run_found_tool include-managed "Rust toolchains (rustup)" rustup update_rustup \
        "${CARGO_HOME:+$CARGO_HOME/bin/rustup}" "${HOME:+$HOME/.cargo/bin/rustup}"
    run_self_updating_tool "Flutter" flutter update_flutter \
        "${HOME:+$HOME/develop/flutter/bin/flutter}" \
        "${HOME:+$HOME/development/flutter/bin/flutter}" \
        "${HOME:+$HOME/flutter/bin/flutter}"
    run_android_sdk_updates "${ANDROID_HOME:-}" "${ANDROID_SDK_ROOT:-}" \
        "${HOME:+$HOME/Android/Sdk}" "$LINUXBREW_PREFIX/share/android-commandlinetools"
}

# Report a pending reboot without ever performing one. The marker file is the
# Debian and Ubuntu convention; `needs-restarting -r` is the DNF and YUM
# equivalent and exits 1 exactly when a reboot is required.
reboot_marker_exists() {
    [[ -f /var/run/reboot-required || -f /run/reboot-required ]]
}

reboot_is_required() {
    if reboot_marker_exists; then
        return 0
    fi

    if have_system_command needs-restarting; then
        local status=0
        run_system_command needs-restarting -r >/dev/null 2>&1 || status=$?
        if (( status == 1 )); then
            return 0
        fi
    fi

    return 1
}

print_summary() {
    local item

    section "Summary"
    printf 'Distribution: %s\n' "$DISTRO_NAME"

    if ((${#SUCCEEDED[@]})); then
        printf '\nCompleted:\n'
        for item in "${SUCCEEDED[@]}"; do
            printf '  - %s\n' "$item"
        done
    fi

    if ((${#PLANNED[@]})); then
        printf '\nPlanned (dry run; not executed):\n'
        for item in "${PLANNED[@]}"; do
            printf '  - %s\n' "$item"
        done
    fi

    if ((${#HELD_BACK[@]})); then
        printf '\nHeld back:\n'
        for item in "${HELD_BACK[@]}"; do
            printf '  - %s\n' "$item"
        done
    fi

    if ((${#SKIPPED[@]})); then
        printf '\nNot installed or skipped:\n'
        for item in "${SKIPPED[@]}"; do
            printf '  - %s\n' "$item"
        done
    fi

    if ((${#FAILED[@]})); then
        printf '\nFailed:\n' >&2
        for item in "${FAILED[@]}"; do
            printf '  - %s\n' "$item" >&2
        done
    fi

    if [[ -n "$INTERRUPTED_BY" ]]; then
        printf '\nInterrupted by %s:\n' "$INTERRUPTED_BY" >&2
        if [[ -n "$CURRENT_TASK" ]]; then
            printf '  - %s (stopped while running; it may be partly applied)\n' "$CURRENT_TASK" >&2
        fi
        printf '  - Any manager that had not started yet was not run.\n' >&2
    fi

    if reboot_is_required; then
        printf '\n[NOTICE] A system reboot is required.\n'
    elif [[ "$SYSTEM_MANAGER" == "rpm-ostree" || "$SYSTEM_MANAGER" == "transactional-update" ]]; then
        printf '\n[NOTICE] Reboot to activate any staged system update.\n'
    fi
}

# Run from the INT and TERM traps. Bash runs a trap only once the foreground
# command has exited, so by now the interrupted updater has stopped. The
# handler only reports: it restores the default dispositions first, so that a
# second Ctrl-C ends the script at once, and it never returns to main, so no
# further updater can start.
handle_interrupt() {
    local signal="$1"
    local status="$2"

    trap - INT TERM
    INTERRUPTED_BY="SIG$signal"
    printf '\n' >&2
    warn "Received SIG$signal. No further updates will be started."
    print_summary
    error "Updates were interrupted before they finished."
    exit "$status"
}

main() {
    while (($#)); do
        case "$1" in
            --system-only)
                DO_ADDITIONAL_MANAGERS=0
                ;;
            --skip-system-update)
                DO_SYSTEM_UPDATE=0
                ;;
            --skip-self-updating-tools)
                DO_SELF_UPDATING_TOOLS=0
                ;;
            --no-cleanup)
                DO_CLEANUP=0
                ;;
            --include-phased-updates)
                INCLUDE_PHASED_UPDATES=1
                ;;
            --dry-run)
                DRY_RUN=1
                ;;
            -h|--help)
                usage
                return 0
                ;;
            -v|--version)
                printf '%s %s\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"
                return 0
                ;;
            *)
                error "Unknown option: $1"
                usage >&2
                return 2
                ;;
        esac
        shift
    done

    if (( ! DO_ADDITIONAL_MANAGERS && ! DO_SYSTEM_UPDATE )); then
        error "--system-only and --skip-system-update cannot be used together."
        return 2
    fi

    if [[ "$(uname -s)" != "Linux" ]]; then
        error "This script supports Linux only."
        return 2
    fi

    if is_root; then
        error "Run this script as a normal user, not as root or through sudo."
        return 2
    fi

    trap 'handle_interrupt INT 130' INT
    trap 'handle_interrupt TERM 143' TERM

    load_os_release
    select_privilege_tool

    if (( DRY_RUN )); then
        print_banner "$DISTRO_NAME" "dry run"
    else
        print_banner "$DISTRO_NAME"
    fi
    info "Detected distribution: $DISTRO_NAME"

    if (( ! DO_SYSTEM_UPDATE )); then
        # Nothing is validated up front: Flatpak user installations and
        # Homebrew need no privileges, and as_root lets sudo or doas prompt
        # on demand for Snap, system Flatpak, and a root-owned Composer or
        # WP-CLI.
        SKIPPED+=("System packages (--skip-system-update)")
    elif detect_system_manager; then
        info "Detected native system manager: $SYSTEM_MANAGER"

        if validate_privileges; then
            run_task "System packages ($SYSTEM_MANAGER)" update_system_packages
        else
            FAILED+=("System packages ($SYSTEM_MANAGER): administrator privileges unavailable")
        fi
    else
        FAILED+=("System packages: no supported native package manager detected")
        error "No supported native package manager was detected."
    fi

    if (( DO_ADDITIONAL_MANAGERS )); then
        if have_system_command snap; then
            run_task "Snap packages" update_snap
        else
            SKIPPED+=("Snap")
        fi

        if have_system_command flatpak; then
            run_task "Flatpak applications and runtimes" update_flatpak
        else
            SKIPPED+=("Flatpak")
        fi

        if find_homebrew; then
            run_task "Homebrew packages" update_homebrew
        else
            SKIPPED+=("Homebrew")
        fi

        # After Homebrew, so that a tool it manages is already up to date.
        if (( DO_SELF_UPDATING_TOOLS )); then
            run_self_updating_tools
        else
            SKIPPED+=("Self-updating tools (--skip-self-updating-tools)")
        fi
    else
        SKIPPED+=("Additional package managers (--system-only)")
    fi

    # From here on there is nothing left to interrupt but the summary itself.
    trap - INT TERM
    print_summary

    if ((${#FAILED[@]})); then
        error "Updates finished with one or more failures."
        return 1
    fi

    if (( DRY_RUN )); then
        info "Dry run completed without executing mutating commands."
    else
        info "All detected package managers completed successfully."
    fi
}

if [[ "${UPDATE_EVERYTHING_TESTING:-0}" != "1" ]]; then
    main "$@"
fi
