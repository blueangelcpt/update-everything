#!/usr/bin/env bash

set -uo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$TEST_DIR/../.." && pwd)"
FIXTURE="$REPO_ROOT/tests/fixtures/macos/softwareupdate-list.txt"

# shellcheck source=tests/shell/assertions.sh
. "$TEST_DIR/assertions.sh"
UPDATE_EVERYTHING_TESTING=1
export UPDATE_EVERYTHING_TESTING
# shellcheck source=macos/update-everything.sh
. "$REPO_ROOT/macos/update-everything.sh"

# Keep every test away from a real Homebrew or self-updating tool on the
# machine running the suite: the locations the script checks point nowhere
# unless a test sets them to a temporary directory of its own.
APPLE_SILICON_HOMEBREW_PREFIX=/nonexistent/update-everything-tests/homebrew
# shellcheck source=tests/shell/self-updating-tools.sh
. "$TEST_DIR/self-updating-tools.sh"

PLATFORM_ONLY_TOOLS='CocoaPods|'

set_fake_homebrew_prefix() {
    APPLE_SILICON_HOMEBREW_PREFIX="$1"
    HOMEBREW_PREFIX_IN_USE="$1"
}

test_help_version_and_invalid_options() {
    local output status
    output="$(main --help 2>&1)"; status=$?
    assert_status 0 "$status" || return 1
    assert_contains "$output" '--dry-run' || return 1
    output="$(main --version 2>&1)"; status=$?
    assert_status 0 "$status" || return 1
    assert_contains "$output" '2.1.1' || return 1
    output="$(main --max-macos-major 0 2>&1)"; status=$?
    assert_status 2 "$status" || return 1
    output="$(main --system-only --skip-system-update 2>&1)"; status=$?
    assert_status 2 "$status" || return 1
    assert_contains "$output" 'cannot be used together'
}

test_platform_and_root_guards() {
    local output status
    run_system_command() { printf 'Linux\n'; }
    is_root() { return 1; }
    output="$(main --system-only 2>&1)"; status=$?
    assert_status 2 "$status" || return 1
    assert_contains "$output" 'supports macOS only' || return 1

    run_system_command() { printf 'Darwin\n'; }
    is_root() { return 0; }
    output="$(main --system-only 2>&1)"; status=$?
    assert_status 2 "$status" || return 1
    assert_contains "$output" 'normal user'
}

expect_decision() {
    local expected="$1" current="$2" target="$3" ceiling="$4" allow="$5" oclp="$6"
    local version="${7:-}" explicit="${8:-0}"
    local status
    MACOS_MAJOR="$current"; MAX_MACOS_MAJOR="$ceiling"
    ALLOW_MAJOR_UPGRADE="$allow"; OCLP_DETECTED="$oclp"
    OCLP_VERSION="$version"; MAX_MACOS_MAJOR_EXPLICIT="$explicit"
    should_install_update 'macOS Test' "$target" 'macOS Test label' >/dev/null
    status=$?
    assert_status "$expected" "$status"
}

test_release_decision_matrix() {
    # A Mac without OpenCore Legacy Patcher has no ceiling of any kind, so
    # only the major-upgrade switch and the downgrade guard apply.
    expect_decision 0 15 15.7.1 '' 0 0 || return 1
    expect_decision 0 26 26.1 '' 0 0 || return 1
    expect_decision 1 15 14.7 '' 1 0 || return 1
    expect_decision 1 15 26.0 '' 0 0 || return 1
    expect_decision 0 15 26.0 '' 1 0 || return 1
    expect_decision 0 15 27.0 '' 1 0 || return 1

    # OCLP 3.x supports macOS 26 Tahoe, but nothing newer.
    expect_decision 0 15 15.7.1 26 0 1 3.0.0 || return 1
    expect_decision 1 15 26.0 26 0 1 3.0.0 || return 1
    expect_decision 0 15 26.0 26 1 1 3.0.0 || return 1
    expect_decision 1 15 27.0 26 1 1 3.0.0 || return 1

    # OCLP 2.5.x and older stop at macOS 15 Sequoia.
    expect_decision 0 15 15.7.1 15 1 1 2.5.1 || return 1
    expect_decision 1 15 26.0 15 1 1 2.5.1 || return 1

    # An explicit --max-macos-major overrides what OCLP is known to support.
    expect_decision 1 15 27.0 26 1 1 3.0.0 1 || return 1
    expect_decision 0 15 27.0 27 1 1 3.0.0 1 || return 1

    MACOS_MAJOR=15; MAX_MACOS_MAJOR=26; ALLOW_MAJOR_UPGRADE=0; OCLP_DETECTED=1
    OCLP_VERSION=3.0.0; MAX_MACOS_MAJOR_EXPLICIT=0
    should_install_update 'Safari' '99.0' 'Safari label' >/dev/null || return 1
    should_install_update '' '' 'macOS malformed label' >/dev/null 2>&1
    assert_status 1 "$?"
}

test_held_back_reasons_name_the_real_limit() {
    local reason
    MACOS_MAJOR=15; MAX_MACOS_MAJOR=26; ALLOW_MAJOR_UPGRADE=1
    OCLP_DETECTED=1; OCLP_VERSION=3.0.0; MAX_MACOS_MAJOR_EXPLICIT=0
    OCLP_VERSION_SOURCE='the active bootloader'
    reason="$(should_install_update 'macOS Next' 27.0 'macOS Next label')"
    assert_contains "$reason" 'OpenCore Legacy Patcher 3.0.0, set by the active bootloader, supports macOS up to 26' || return 1

    OCLP_VERSION=
    OCLP_VERSION_SOURCE='the active bootloader version could not be read from NVRAM'
    reason="$(should_install_update 'macOS Next' 27.0 'macOS Next label')"
    assert_contains "$reason" 'could not be confirmed (the active bootloader version could not be read from NVRAM)' || return 1

    MAX_MACOS_MAJOR_EXPLICIT=1
    reason="$(should_install_update 'macOS Next' 27.0 'macOS Next label')"
    assert_contains "$reason" 'configured maximum' || return 1

    # Without OCLP the reason never mentions it.
    OCLP_DETECTED=0; MAX_MACOS_MAJOR=; MAX_MACOS_MAJOR_EXPLICIT=0; ALLOW_MAJOR_UPGRADE=0
    reason="$(should_install_update 'macOS Next' 27.0 'macOS Next label')"
    assert_contains "$reason" 'needs --allow-major-upgrade' || return 1
    assert_not_contains "$reason" 'OpenCore'
}

test_ceiling_comes_from_the_oclp_version() {
    # No OCLP means no ceiling, whatever was there before.
    OCLP_DETECTED=0; OCLP_VERSION=; MAX_MACOS_MAJOR=99; MAX_MACOS_MAJOR_EXPLICIT=0
    resolve_macos_ceiling
    assert_equal '' "$MAX_MACOS_MAJOR" || return 1

    OCLP_DETECTED=1; OCLP_VERSION=3.0.0; MAX_MACOS_MAJOR=
    resolve_macos_ceiling
    assert_equal 26 "$MAX_MACOS_MAJOR" || return 1

    # An OCLP generation newer than the one verified here stays conservative.
    OCLP_VERSION=4.1.0; MAX_MACOS_MAJOR=
    resolve_macos_ceiling
    assert_equal 26 "$MAX_MACOS_MAJOR" || return 1

    OCLP_VERSION=2.5.1; MAX_MACOS_MAJOR=
    resolve_macos_ceiling
    assert_equal 15 "$MAX_MACOS_MAJOR" || return 1

    # An unreadable version is treated as an old one.
    OCLP_VERSION=; MAX_MACOS_MAJOR=
    resolve_macos_ceiling
    assert_equal 15 "$MAX_MACOS_MAJOR" || return 1

    OCLP_VERSION=2.5.1; MAX_MACOS_MAJOR=27; MAX_MACOS_MAJOR_EXPLICIT=1
    resolve_macos_ceiling
    assert_equal 27 "$MAX_MACOS_MAJOR"
}

# Replace the three OCLP component readers with fixed answers. An empty
# argument makes that component unreadable.
mock_oclp_components() {
    MOCK_OCLP_APP="$1"; MOCK_OCLP_BOOTLOADER="$2"; MOCK_OCLP_ROOT_PATCH="$3"
    # Invoked indirectly through detect_oclp_version.
    # shellcheck disable=SC2317
    oclp_bundle_version() {
        [[ "$1" == '/Applications/OpenCore-Patcher.app' && -n "$MOCK_OCLP_APP" ]] || return 1
        printf '%s\n' "$MOCK_OCLP_APP"
    }
    # shellcheck disable=SC2317
    oclp_bootloader_version() {
        [[ -n "$MOCK_OCLP_BOOTLOADER" ]] || return 1
        printf '%s\n' "$MOCK_OCLP_BOOTLOADER"
    }
    # The real property list stores the value with a leading "v".
    # shellcheck disable=SC2317
    oclp_root_patch_version() {
        [[ -n "$MOCK_OCLP_ROOT_PATCH" ]] || return 1
        printf 'v%s\n' "$MOCK_OCLP_ROOT_PATCH"
    }
}

test_version_comparison() {
    version_is_older 2.5.1 3.0.0 || return 1
    version_is_older 3.0.0 3.0.1 || return 1
    version_is_older 2.9 2.10 || return 1
    version_is_older 3.0.0 2.5.1 && return 1
    version_is_older 3.0 3.0.0 && return 1
    version_is_older 3.0.0 3.0 && return 1
    version_is_older 10.0 9.9 && return 1
    return 0
}

# Review finding: the root patch property list also holds "OS Version" and
# "PatcherSupportPkg", and `plutil -p` sorts "OS Version" first. Reading any
# key but the exact one turned OCLP 2.5.1 into "15.7.1", whose major version
# of 15 then unlocked macOS 26.
test_root_patch_version_reads_only_the_exact_key() {
    local requested=""
    oclp_root_patch_plist_readable() { return 0; }
    run_system_command() {
        # The script sets IFS to newline and tab, so join the words explicitly.
        local IFS=' '
        requested="$*"
        case "$requested" in
            "defaults read /System/Library/CoreServices/OpenCore-Legacy-Patcher OpenCore Legacy Patcher")
                printf 'v2.5.1\n' ;;
            plutil*)
                printf '{\n  "Commit URL" => "x"\n  "OS Version" => "15.7.1 (24G231)"\n'
                printf '  "OpenCore Legacy Patcher" => "v2.5.1"\n  "PatcherSupportPkg" => "v1.9.6"\n}\n' ;;
            *)
                printf '15.7.1\n' ;;
        esac
    }
    oclp_root_patch_version >/dev/null
    assert_equal 'defaults read /System/Library/CoreServices/OpenCore-Legacy-Patcher OpenCore Legacy Patcher' \
        "$requested" || return 1
    assert_equal 2.5.1 "$(oclp_root_patch_version | first_version_in)" || return 1

    # A missing key yields no version rather than another key's value.
    run_system_command() { return 1; }
    assert_equal '' "$(oclp_root_patch_version | first_version_in)" || return 1

    # The reviewer's scenario end to end: no application, a 2.5.1 bootloader,
    # and a root patch list. The ceiling must stay at macOS 15.
    mock_oclp_components '' 2.5.1 2.5.1
    OCLP_DETECTED=1; MAX_MACOS_MAJOR=; MAX_MACOS_MAJOR_EXPLICIT=0
    detect_oclp_version && return 1
    resolve_macos_ceiling
    assert_equal 15 "$MAX_MACOS_MAJOR"
}

test_bootloader_version_is_the_nvram_value() {
    oclp_nvram_present() { return 0; }
    run_system_command() {
        printf '4D1FDA02-38C7-4A6A-9CC6-4BCCA8B30102:OCLP-Version\t2.5.1\n'
    }
    assert_equal 2.5.1 "$(oclp_bootloader_version | first_version_in)" || return 1

    # Output without the name-tab-value shape is not trusted.
    run_system_command() { printf 'unexpected 3.0.0\n'; }
    assert_equal '' "$(oclp_bootloader_version | first_version_in)" || return 1

    oclp_nvram_present() { return 1; }
    oclp_bootloader_version && return 1
    return 0
}

# Review finding: OCLP updates the application, the bootloader and the root
# patches as three separate steps. A 3.x application over a 2.5.x bootloader
# must not unlock macOS 26, so the oldest component decides.
test_oldest_oclp_component_sets_the_version() {
    local reason
    OCLP_DETECTED=1; MACOS_MAJOR=15; ALLOW_MAJOR_UPGRADE=1; MAX_MACOS_MAJOR_EXPLICIT=0

    mock_oclp_components 3.0.1 2.5.1 3.0.1
    detect_oclp_version || return 1
    assert_equal 2.5.1 "$OCLP_VERSION" || return 1
    assert_equal 'the active bootloader' "$OCLP_VERSION_SOURCE" || return 1
    assert_equal '/Applications/OpenCore-Patcher.app' "$OCLP_APP_SOURCE" || return 1
    oclp_components_differ || return 1
    MAX_MACOS_MAJOR=; resolve_macos_ceiling
    assert_equal 15 "$MAX_MACOS_MAJOR" || return 1
    reason="$(should_install_update 'macOS Tahoe 26.0' 26.0 'macOS Tahoe 26.0-25A354')" && return 1
    assert_contains "$reason" 'set by the active bootloader' || return 1

    # Root patches still from 2.5.1 after updating the app and the bootloader.
    mock_oclp_components 3.0.0 3.0.0 2.5.1
    detect_oclp_version || return 1
    assert_equal 2.5.1 "$OCLP_VERSION" || return 1
    assert_equal 'the root patches' "$OCLP_VERSION_SOURCE" || return 1

    # An application older than the bootloader limits it just the same.
    mock_oclp_components 2.5.1 3.0.0 ''
    detect_oclp_version || return 1
    assert_equal 2.5.1 "$OCLP_VERSION" || return 1
    assert_equal 'the application' "$OCLP_VERSION_SOURCE" || return 1

    # Only a fully updated 3.x installation unlocks macOS 26.
    mock_oclp_components 3.0.1 3.0.0 3.0.0
    detect_oclp_version || return 1
    assert_equal 3.0.0 "$OCLP_VERSION" || return 1
    MAX_MACOS_MAJOR=; resolve_macos_ceiling
    assert_equal 26 "$MAX_MACOS_MAJOR" || return 1
    should_install_update 'macOS Tahoe 26.0' 26.0 'macOS Tahoe 26.0-25A354' >/dev/null || return 1

    # Matching versions are not reported as a partial update; a Mac that has
    # never needed root patches records none.
    mock_oclp_components 3.0.0 3.0.0 ''
    detect_oclp_version || return 1
    oclp_components_differ && return 1
    return 0
}

test_oclp_version_needs_the_bootloader_and_the_application() {
    local reason
    OCLP_DETECTED=1; MACOS_MAJOR=15; ALLOW_MAJOR_UPGRADE=1; MAX_MACOS_MAJOR_EXPLICIT=0

    mock_oclp_components 3.0.1 '' 3.0.1
    detect_oclp_version && return 1
    assert_equal '' "$OCLP_VERSION" || return 1
    assert_contains "$OCLP_VERSION_SOURCE" 'bootloader' || return 1
    MAX_MACOS_MAJOR=; resolve_macos_ceiling
    assert_equal 15 "$MAX_MACOS_MAJOR" || return 1
    reason="$(should_install_update 'macOS Tahoe 26.0' 26.0 'macOS Tahoe 26.0-25A354')" && return 1
    assert_contains "$reason" 'could not be confirmed' || return 1

    mock_oclp_components '' 3.0.0 3.0.0
    detect_oclp_version && return 1
    assert_contains "$OCLP_VERSION_SOURCE" 'application' || return 1
    MAX_MACOS_MAJOR=; resolve_macos_ceiling
    assert_equal 15 "$MAX_MACOS_MAJOR" || return 1

    # The summary names every component, readable or not.
    assert_equal 'application unreadable, active bootloader 3.0.0, root patches 3.0.0' \
        "$(describe_oclp_components)"
}

test_apple_silicon_never_looks_for_oclp() {
    # OCLP only ever runs on Intel, so every trace is ignored on arm64.
    oclp_path_exists() { return 0; }
    oclp_nvram_present() { return 0; }
    oclp_device_tree_present() { return 0; }
    ARCHITECTURE=arm64; OCLP_DETECTED=0; OCLP_EVIDENCE=
    detect_oclp && return 1
    assert_equal 0 "$OCLP_DETECTED" || return 1
    assert_equal '' "$OCLP_EVIDENCE"
}

test_without_oclp_nothing_mentions_it() {
    local output
    MACOS_NAME=macOS; MACOS_VERSION=27.0.1; HARDWARE_MODEL='Test Mac'
    ARCHITECTURE=arm64; OCLP_DETECTED=0; OCLP_VERSION=; OCLP_EVIDENCE=
    MAX_MACOS_MAJOR=; MAX_MACOS_MAJOR_EXPLICIT=0
    RESTART_REQUIRED=0; MACOS_UPDATE_INSTALLED=0
    SUCCEEDED=('macOS updates'); FAILED=(); SKIPPED=(); HELD_BACK=(); PLANNED=()
    output="$(print_summary 2>&1)"
    assert_not_contains "$output" 'OpenCore' || return 1
    assert_not_contains "$output" 'OCLP' || return 1
    assert_not_contains "$output" 'Ceiling' || return 1

    output="$(main --help 2>&1)"
    assert_not_contains "$output" 'OpenCore' || return 1
    assert_not_contains "$output" 'max-macos-major' || return 1

    # The ceiling is reported again as soon as one applies.
    OCLP_DETECTED=1; OCLP_VERSION=3.0.0; OCLP_EVIDENCE='test evidence'
    MAX_MACOS_MAJOR=26
    output="$(print_summary 2>&1)"
    assert_contains "$output" 'OpenCore Legacy Patcher: 3.0.0' || return 1
    assert_contains "$output" 'Ceiling for major upgrades: macOS 26' || return 1
    output="$(usage 2>&1)"
    assert_contains "$output" '--max-macos-major'
}

test_oclp_detection_evidence() {
    oclp_path_exists() { [[ "$1" == '/Library/Application Support/Dortania' ]]; }
    oclp_nvram_present() { return 0; }
    oclp_device_tree_present() { return 0; }
    ARCHITECTURE=x86_64; OCLP_DETECTED=0; OCLP_EVIDENCE=
    detect_oclp || return 1
    assert_equal 1 "$OCLP_DETECTED" || return 1
    assert_contains "$OCLP_EVIDENCE" '/Library/Application Support/Dortania' || return 1
    assert_contains "$OCLP_EVIDENCE" 'OCLP-Version NVRAM variable' || return 1
    assert_contains "$OCLP_EVIDENCE" 'OpenCore device tree entry'
}

test_softwareupdate_parser() {
    local records label title version action count
    records="$(parse_software_updates < "$FIXTURE")"
    count=0
    while IFS=$'\034' read -r label title version action; do
        count=$((count + 1))
        if (( count == 1 )); then
            assert_equal 'macOS Sequoia 15.7.1-24G231' "$label" || return 1
            assert_equal 'macOS Sequoia 15.7.1' "$title" || return 1
            assert_equal restart "$action" || return 1
        elif (( count == 2 )); then
            assert_equal 'Safari 18.6-18.6' "$label" || return 1
            assert_equal '' "$action" || return 1
        fi
    done <<EOF
$records
EOF
    assert_equal 3 "$count"
}

test_failed_install_does_not_set_restart_or_oclp_notice() {
    local output status
    list_software_updates() { cat "$FIXTURE"; }
    as_root() {
        case "$*" in
            *'macOS Sequoia'*) return 9 ;;
            *) return 0 ;;
        esac
    }
    MACOS_MAJOR=15; MAX_MACOS_MAJOR=26; ALLOW_MAJOR_UPGRADE=0
    MAX_MACOS_MAJOR_EXPLICIT=0; ARCHITECTURE=x86_64
    OCLP_DETECTED=1; OCLP_VERSION=3.0.0; DRY_RUN=0
    RESTART_REQUIRED=0; MACOS_UPDATE_INSTALLED=0; HELD_BACK=()
    output="$(update_macos 2>&1)"; status=$?
    assert_status 1 "$status" || return 1
    assert_equal 0 "$RESTART_REQUIRED" || return 1
    assert_equal 0 "$MACOS_UPDATE_INSTALLED" || return 1
    assert_contains "$output" 'Failed to install update'
}

test_successful_macos_install_sets_restart_and_oclp_notice() {
    local output
    list_software_updates() { cat "$FIXTURE"; }
    as_root() { return 0; }
    MACOS_MAJOR=15; MAX_MACOS_MAJOR=26; ALLOW_MAJOR_UPGRADE=0
    MAX_MACOS_MAJOR_EXPLICIT=0; ARCHITECTURE=arm64
    OCLP_DETECTED=1; OCLP_VERSION=3.0.0; OCLP_EVIDENCE='test evidence'
    DRY_RUN=0; RESTART_REQUIRED=0; MACOS_UPDATE_INSTALLED=0
    update_macos >/dev/null 2>&1 || return 1
    assert_equal 1 "$RESTART_REQUIRED" || return 1
    assert_equal 1 "$MACOS_UPDATE_INSTALLED" || return 1
    MACOS_NAME=macOS; MACOS_VERSION=15.7; HARDWARE_MODEL='Test Mac'
    SUCCEEDED=('macOS updates'); FAILED=(); SKIPPED=(); HELD_BACK=(); PLANNED=()
    output="$(print_summary 2>&1)"
    assert_contains "$output" 're-apply' || return 1
    assert_contains "$output" 'restart is required'
}

test_dry_run_never_marks_update_installed() {
    local output
    list_software_updates() { cat "$FIXTURE"; }
    is_root() { return 1; }
    DRY_RUN=1; PRIVILEGE_TOOL=/usr/bin/sudo; MACOS_MAJOR=15; MAX_MACOS_MAJOR=
    MAX_MACOS_MAJOR_EXPLICIT=0; ALLOW_MAJOR_UPGRADE=0
    OCLP_DETECTED=0; OCLP_VERSION=; ARCHITECTURE=x86_64
    RESTART_REQUIRED=0; MACOS_UPDATE_INSTALLED=0
    output="$(update_macos 2>&1)" || return 1
    assert_contains "$output" '[DRY-RUN]' || return 1
    assert_contains "$output" 'macOS\ Sequoia\ 15.7.1-24G231' || return 1
    assert_equal 0 "$RESTART_REQUIRED" || return 1
    assert_equal 0 "$MACOS_UPDATE_INSTALLED"
}

test_malformed_softwareupdate_output_fails_closed() {
    local output status
    list_software_updates() {
        printf 'Software Update found something in an unknown format\n'
    }
    output="$(update_macos 2>&1)"; status=$?
    assert_status 1 "$status" || return 1
    assert_contains "$output" 'could not be parsed safely' || return 1

    list_software_updates() { printf 'No new software available.\n'; }
    output="$(update_macos 2>&1)"; status=$?
    assert_status 0 "$status" || return 1
    assert_contains "$output" 'No macOS updates are available'
}

test_held_back_summary_and_failure_isolation() {
    local output
    # Invoked indirectly through run_task.
    # shellcheck disable=SC2317
    fail_manager() { return 4; }
    # Invoked indirectly through run_task.
    # shellcheck disable=SC2317
    pass_manager() { return 0; }
    DRY_RUN=0; FAILED=(); SUCCEEDED=(); SKIPPED=(); PLANNED=()
    HELD_BACK=('macOS update: future release (above maximum)')
    run_task 'first manager' fail_manager
    run_task 'second manager' pass_manager
    assert_equal 1 "${#FAILED[@]}" || return 1
    assert_equal 1 "${#SUCCEEDED[@]}" || return 1
    MACOS_NAME=macOS; MACOS_VERSION=15.7; HARDWARE_MODEL=; ARCHITECTURE=x86_64
    OCLP_DETECTED=0; OCLP_VERSION=; MAX_MACOS_MAJOR=; RESTART_REQUIRED=0
    output="$(print_summary 2>&1)"
    assert_contains "$output" 'Held back:' || return 1
    assert_contains "$output" 'future release'
}

expect_interrupted_run() {
    local signal="$1" expected_status="$2"
    local output status
    INTERRUPT_SIGNAL="$signal"
    run_system_command() { printf 'Darwin\n'; }
    is_root() { return 1; }
    load_system_information() {
        MACOS_NAME=macOS; MACOS_VERSION=15.7; MACOS_MAJOR=15
        HARDWARE_MODEL='Test Mac'; ARCHITECTURE=arm64
    }
    select_privilege_tool() { PRIVILEGE_TOOL=/usr/bin/sudo; }
    detect_oclp() { return 1; }
    validate_privileges() { return 0; }
    # Invoked indirectly through main/run_task.
    # shellcheck disable=SC2317
    update_macos() { return 0; }
    have_command() { [[ "$1" == brew || "$1" == port ]]; }
    # shellcheck disable=SC2317
    update_homebrew() { signal_current_shell "$INTERRUPT_SIGNAL"; printf 'HOMEBREW-CONTINUED\n'; }
    # shellcheck disable=SC2317
    update_macports() { printf 'MACPORTS-STARTED\n'; }
    MAX_MACOS_MAJOR=25; OCLP_DETECTED=0; RESTART_REQUIRED=0; DRY_RUN=0
    SUCCEEDED=(); FAILED=(); SKIPPED=(); HELD_BACK=(); PLANNED=()

    output="$(main 2>&1)"; status=$?
    assert_status "$expected_status" "$status" || return 1
    assert_contains "$output" "Received SIG$signal" || return 1
    assert_contains "$output" "Update Everything $SCRIPT_VERSION" || return 1
    assert_contains "$output" '==> Summary' || return 1
    assert_contains "$output" '- macOS updates' || return 1
    assert_contains "$output" "Interrupted by SIG$signal:" || return 1
    assert_contains "$output" '- Homebrew formulae and casks (stopped while running' || return 1
    assert_not_contains "$output" 'HOMEBREW-CONTINUED' || return 1
    assert_not_contains "$output" 'MACPORTS-STARTED' || return 1
    assert_not_contains "$output" 'All detected package managers completed'
}

test_homebrew_found_off_path_on_both_architectures() {
    local output
    make_fake_tool_root || return 1
    have_command() { return 1; }
    APPLE_SILICON_HOMEBREW_PREFIX="$FAKE_ROOT/homebrew"

    BREW_COMMAND=brew
    if find_homebrew >/dev/null 2>&1; then
        fail 'find_homebrew found a brew that does not exist'
        return 1
    fi

    # An Intel Mac keeps brew in /usr/local/bin.
    make_fake_tool "$LOCAL_PREFIX/bin/brew" || return 1
    find_homebrew > "$FAKE_ROOT/out" 2>&1 || return 1
    assert_equal "$LOCAL_PREFIX/bin/brew" "$BREW_COMMAND" || return 1
    assert_contains "$(cat "$FAKE_ROOT/out")" 'Homebrew is not on PATH' || return 1

    # The Apple silicon prefix is checked first.
    make_fake_tool "$APPLE_SILICON_HOMEBREW_PREFIX/bin/brew" || return 1
    find_homebrew >/dev/null 2>&1 || return 1
    assert_equal "$APPLE_SILICON_HOMEBREW_PREFIX/bin/brew" "$BREW_COMMAND" || return 1

    # brew on PATH wins, and is run by name.
    have_command() { [[ "$1" == brew ]]; }
    find_homebrew >/dev/null 2>&1 || return 1
    assert_equal brew "$BREW_COMMAND" || return 1

    have_command() { return 1; }
    find_homebrew >/dev/null 2>&1 || return 1
    DRY_RUN=1; DO_CLEANUP=1; DO_GREEDY_CASKS=0
    output="$(update_homebrew 2>&1)" || return 1
    # Homebrew 7 would otherwise stop to ask before upgrading.
    assert_contains "$output" "env HOMEBREW_NO_ASK=1 $(printf '%q' "$APPLE_SILICON_HOMEBREW_PREFIX/bin/brew") upgrade"
}

test_macos_tool_package_managers() {
    local in_use path expected actual
    APPLE_SILICON_HOMEBREW_PREFIX=/opt/homebrew
    LOCAL_PREFIX=/usr/local
    MACPORTS_PREFIX=/opt/local
    # Each row names the Homebrew in use. An Intel Homebrew left in /usr/local
    # on an Apple silicon Mac is not the one in use, so its files are not
    # treated as managed.
    while IFS='|' read -r in_use path expected; do
        HOMEBREW_PREFIX_IN_USE="$in_use"
        actual="$(tool_package_manager "$path")" || actual=none
        assert_equal "$expected" "$actual" || return 1
    done <<'EOF_PATHS'
/opt/homebrew|/opt/homebrew/Cellar/composer/2.8/bin/composer|Homebrew
/opt/homebrew|/opt/homebrew/Caskroom/flutter/3.27/flutter/bin/flutter|Homebrew
/opt/homebrew|/usr/local/Caskroom/flutter/3.27/flutter/bin/flutter|none
/opt/homebrew|/usr/local/Cellar/wp-cli/2.11/bin/wp|none
/usr/local|/usr/local/Cellar/wp-cli/2.11/bin/wp|Homebrew
/usr/local|/usr/local/Caskroom/codex/0.147/codex|Homebrew
/usr/local|/usr/local/bin/composer|none
/usr/local|/opt/homebrew/Cellar/composer/2.8/bin/composer|none
|/opt/homebrew/Cellar/composer/2.8/bin/composer|none
/opt/homebrew|/opt/local/bin/composer|MacPorts
/opt/homebrew|/nix/store/abc-composer/bin/composer|Nix
/opt/homebrew|/Users/someone/.local/bin/codex|none
/opt/homebrew|/Users/someone/development/flutter/bin/flutter|none
EOF_PATHS
}

test_second_homebrew_is_named_in_the_summary() {
    make_fake_tool_root || return 1
    APPLE_SILICON_HOMEBREW_PREFIX="$FAKE_ROOT/homebrew"
    make_fake_tool "$APPLE_SILICON_HOMEBREW_PREFIX/bin/brew" || return 1
    HOMEBREW_PREFIX_IN_USE="$APPLE_SILICON_HOMEBREW_PREFIX"
    HELD_BACK=()

    note_unused_homebrew 2>/dev/null
    assert_equal 0 "${#HELD_BACK[@]}" || return 1

    make_fake_tool "$LOCAL_PREFIX/bin/brew" || return 1
    note_unused_homebrew 2>/dev/null
    assert_equal 1 "${#HELD_BACK[@]}" || return 1
    assert_contains "${HELD_BACK[0]}" "Homebrew at $LOCAL_PREFIX: a second installation, not updated" || return 1

    # With no Homebrew in use there is nothing to compare against.
    HOMEBREW_PREFIX_IN_USE=""; HELD_BACK=()
    note_unused_homebrew 2>/dev/null
    assert_equal 0 "${#HELD_BACK[@]}"
}

test_skip_self_updating_tools_option() {
    local output status
    run_system_command() { printf 'Darwin\n'; }
    is_root() { return 1; }
    load_system_information() {
        MACOS_NAME=macOS; MACOS_VERSION=15.7; MACOS_MAJOR=15
        HARDWARE_MODEL='Test Mac'; ARCHITECTURE=arm64
    }
    select_privilege_tool() { PRIVILEGE_TOOL=/usr/bin/sudo; }
    detect_oclp() { return 1; }
    have_command() { return 1; }
    # shellcheck disable=SC2317
    run_self_updating_tools() { printf 'TOOLS-UPDATED\n'; }
    MAX_MACOS_MAJOR=; OCLP_DETECTED=0; RESTART_REQUIRED=0; DRY_RUN=0
    SUCCEEDED=(); FAILED=(); SKIPPED=(); HELD_BACK=(); PLANNED=()

    output="$(main --skip-system-update 2>&1)"; status=$?
    assert_status 0 "$status" || return 1
    assert_contains "$output" 'TOOLS-UPDATED' || return 1

    output="$(main --skip-system-update --skip-self-updating-tools 2>&1)"; status=$?
    assert_status 0 "$status" || return 1
    assert_not_contains "$output" 'TOOLS-UPDATED' || return 1
    assert_contains "$output" '- Self-updating tools (--skip-self-updating-tools)' || return 1

    output="$(main --help 2>&1)"
    assert_contains "$output" '--skip-self-updating-tools'
}

test_sigint_prints_summary_and_exits_130() {
    expect_interrupted_run INT 130
}

test_sigterm_prints_summary_and_exits_143() {
    expect_interrupted_run TERM 143
}

test_start_up_banner() {
    check_start_up_banner 'macOS 14.6'
}

run_test 'help, version, invalid and conflicting options' test_help_version_and_invalid_options
run_test 'supported platform and root guards' test_platform_and_root_guards
run_test 'complete macOS/OCLP release decision matrix' test_release_decision_matrix
run_test 'held-back reasons name the real limit' test_held_back_reasons_name_the_real_limit
run_test 'ceiling comes from the installed OCLP version' test_ceiling_comes_from_the_oclp_version
run_test 'dotted versions compare numerically' test_version_comparison
run_test 'root patch version comes from the exact plist key' test_root_patch_version_reads_only_the_exact_key
run_test 'bootloader version is the NVRAM value' test_bootloader_version_is_the_nvram_value
run_test 'oldest OCLP component sets the version' test_oldest_oclp_component_sets_the_version
run_test 'OCLP version needs the bootloader and the application' test_oclp_version_needs_the_bootloader_and_the_application
run_test 'Apple silicon never looks for OCLP' test_apple_silicon_never_looks_for_oclp
run_test 'no OCLP means no OCLP or ceiling in the output' test_without_oclp_nothing_mentions_it
run_test 'OCLP filesystem, NVRAM, and device-tree evidence' test_oclp_detection_evidence
run_test 'softwareupdate parsing including empty fields' test_softwareupdate_parser
run_test 'failed installs do not set restart or OCLP state' test_failed_install_does_not_set_restart_or_oclp_notice
run_test 'successful macOS update sets restart and OCLP notice' test_successful_macos_install_sets_restart_and_oclp_notice
run_test 'dry run makes no installed/restart claims' test_dry_run_never_marks_update_installed
run_test 'malformed softwareupdate output fails closed' test_malformed_softwareupdate_output_fails_closed
run_test 'held-back summary and manager failure isolation' test_held_back_summary_and_failure_isolation
run_test 'SIGINT prints the summary and exits 130' test_sigint_prints_summary_and_exits_130
run_test 'SIGTERM prints the summary and exits 143' test_sigterm_prints_summary_and_exits_143
run_test 'start-up banner forms, alignment and colour' test_start_up_banner
# make_fake_ruby path user-gem-dir gem-dir
# A Ruby that answers update_cocoapods' one question, giving a gem command
# beside itself named the way RbConfig names it, and that gem command, which
# exits 99 if it is ever run.
make_fake_ruby() {
    local gem
    gem="${1%/*}/$(basename "$1" | sed 's/^ruby/gem/')"
    mkdir -p "${1%/*}" || return 1
    printf '#!/bin/sh\nprintf "%%s\\n" %q %q %q\n' "$gem" "$2" "$3" > "$1" &&
    chmod +x "$1" &&
    make_fake_tool "$gem"
}

# make_fake_pod path shebang
make_fake_pod() {
    mkdir -p "${1%/*}" &&
    printf '#!%s\nexit 99\n' "$2" > "$1" &&
    chmod +x "$1"
}

test_cocoapods_user_gem_updates_with_its_own_ruby() {
    local output ruby user_dir
    make_fake_tool_root || return 1
    ruby="$FAKE_ROOT/ports/bin/ruby3.4"
    user_dir="$HOME/.local/share/gem/ruby/3.4.0"
    make_fake_ruby "$ruby" "$user_dir" "$FAKE_ROOT/ports/lib/ruby3.4/gems/3.4.0" || return 1
    make_fake_pod "$user_dir/bin/pod" "$ruby" || return 1
    reset_task_lists; DRY_RUN=1

    # Found off PATH in the per-user gem directory, and updated with the gem
    # command of the Ruby its first line names.
    run_self_updating_tool CocoaPods pod update_cocoapods \
        "$HOME"/.local/share/gem/ruby/*/bin/pod "$HOME"/.gem/ruby/*/bin/pod > "$FAKE_ROOT/out" 2>&1
    output="$(cat "$FAKE_ROOT/out")"
    assert_contains "$output" "$(printf '%q %q' "$ruby" "$FAKE_ROOT/ports/bin/gem3.4") update --user-install --no-document cocoapods" || return 1
    assert_not_contains "$output" 'sudo' || return 1
    assert_equal 'CocoaPods' "${PLANNED[*]}"
}

test_cocoapods_in_a_ruby_the_caller_owns_updates_in_place() {
    local output ruby
    make_fake_tool_root || return 1
    ruby="$HOME/.rbenv/versions/3.3.0/bin/ruby"
    mkdir -p "$HOME/.rbenv/versions/3.3.0/lib/ruby/gems/3.3.0" || return 1
    make_fake_ruby "$ruby" "$HOME/.gem/ruby/3.3.0" "$HOME/.rbenv/versions/3.3.0/lib/ruby/gems/3.3.0" || return 1
    make_fake_pod "$HOME/.rbenv/versions/3.3.0/bin/pod" '/usr/bin/env ruby' || return 1
    lookup_on_path() {
        case "$1" in
            pod) printf '%s\n' "$HOME/.rbenv/versions/3.3.0/bin/pod" ;;
            ruby) printf '%s\n' "$HOME/.rbenv/versions/3.3.0/bin/ruby" ;;
            *) return 1 ;;
        esac
    }
    reset_task_lists; DRY_RUN=1

    run_self_updating_tool CocoaPods pod update_cocoapods > "$FAKE_ROOT/out" 2>&1
    output="$(cat "$FAKE_ROOT/out")"
    assert_contains "$output" "$(printf '%q %q' "$ruby" "${ruby%/*}/gem") update --no-document cocoapods" || return 1
    assert_not_contains "$output" '--user-install' || return 1
    assert_equal 'CocoaPods' "${PLANNED[*]}"
}

test_cocoapods_behind_a_version_manager_shim_updates_its_target() {
    local output manager ruby_bin
    make_fake_tool_root || return 1
    ruby_bin="$HOME/.rbenv/versions/3.3.0/bin"
    mkdir -p "$HOME/.rbenv/versions/3.3.0/lib/ruby/gems/3.3.0" || return 1
    make_fake_ruby "$ruby_bin/ruby" "$HOME/.gem/ruby/3.3.0" "$HOME/.rbenv/versions/3.3.0/lib/ruby/gems/3.3.0" || return 1
    make_fake_pod "$ruby_bin/pod" '/usr/bin/env ruby' || return 1
    # The shim on PATH names bash, as rbenv's shims do, and rbenv answers
    # which pod it runs.
    make_fake_pod "$HOME/.rbenv/shims/pod" '/usr/bin/env bash' || return 1
    manager="$FAKE_ROOT/rbenv"
    {
        printf '#!/bin/sh\n'
        # shellcheck disable=SC2016  # written for the fake rbenv to expand
        printf '[ "$1 $2" = "which pod" ] && printf "%%s\\n" %q\n' "$ruby_bin/pod"
    } > "$manager" && chmod +x "$manager" || return 1
    lookup_on_path() {
        case "$1" in
            pod) printf '%s\n' "$HOME/.rbenv/shims/pod" ;;
            rbenv) printf '%s\n' "$FAKE_ROOT/rbenv" ;;
            ruby) printf '%s\n' "$HOME/.rbenv/versions/3.3.0/bin/ruby" ;;
            *) return 1 ;;
        esac
    }
    reset_task_lists; DRY_RUN=1

    run_self_updating_tool CocoaPods pod update_cocoapods > "$FAKE_ROOT/out" 2>&1
    output="$(cat "$FAKE_ROOT/out")"
    assert_contains "$output" "$(printf '%q %q' "$ruby_bin/ruby" "$ruby_bin/gem") update --no-document cocoapods" || return 1
    assert_equal 'CocoaPods' "${PLANNED[*]}" || return 1

    # A shim whose manager cannot be found is reported, not guessed at.
    lookup_on_path() { [[ "$1" == pod ]] && printf '%s\n' "$HOME/.rbenv/shims/pod"; }
    reset_task_lists
    run_self_updating_tool CocoaPods pod update_cocoapods > "$FAKE_ROOT/out" 2>&1
    assert_contains "$(cat "$FAKE_ROOT/out")" 'directly or through rbenv, asdf, or mise' || return 1
    assert_equal 'CocoaPods (exit 1)' "${FAILED[*]}"
}

test_cocoapods_for_every_user_is_never_elevated() {
    local output ruby
    make_fake_tool_root || return 1
    ruby="$FAKE_ROOT/system/bin/ruby"
    make_fake_ruby "$ruby" "$HOME/.gem/ruby/2.6.0" /nonexistent/update-everything-tests/system-gems || return 1
    make_fake_pod "$LOCAL_PREFIX/bin/pod" "$ruby" || return 1
    lookup_on_path() { [[ "$1" == pod ]] && printf '%s\n' "$LOCAL_PREFIX/bin/pod"; }
    reset_task_lists; DRY_RUN=1

    run_self_updating_tool CocoaPods pod update_cocoapods > "$FAKE_ROOT/out" 2>&1
    output="$(cat "$FAKE_ROOT/out")"
    assert_contains "$output" 'gems are never updated with administrator rights' || return 1
    assert_contains "$output" 'gem install --user-install cocoapods' || return 1
    assert_not_contains "$output" '[DRY-RUN]' || return 1
    assert_equal 'CocoaPods (exit 1)' "${FAILED[*]}"
}

test_cocoapods_without_a_ruby_fails_clearly() {
    local output
    make_fake_tool_root || return 1
    make_fake_pod "$HOME/.gem/ruby/3.4.0/bin/pod" /bin/sh || return 1
    reset_task_lists; DRY_RUN=1

    run_self_updating_tool CocoaPods pod update_cocoapods "$HOME"/.gem/ruby/*/bin/pod > "$FAKE_ROOT/out" 2>&1
    output="$(cat "$FAKE_ROOT/out")"
    assert_contains "$output" 'does not name a Ruby that could be found' || return 1
    assert_equal 'CocoaPods (exit 1)' "${FAILED[*]}"
}

test_cocoapods_from_homebrew_or_macports_is_left_to_them() {
    make_fake_tool_root || return 1
    set_fake_homebrew_prefix "$FAKE_ROOT/homebrew"
    make_fake_pod "$FAKE_ROOT/homebrew/Cellar/cocoapods/1.17.0/bin/pod" "$FAKE_ROOT/homebrew/opt/ruby/bin/ruby" || return 1
    mkdir -p "$FAKE_ROOT/homebrew/bin" || return 1
    ln -s ../Cellar/cocoapods/1.17.0/bin/pod "$FAKE_ROOT/homebrew/bin/pod" || return 1
    lookup_on_path() { [[ "$1" == pod ]] && printf '%s\n' "$FAKE_ROOT/homebrew/bin/pod"; }
    reset_task_lists; DRY_RUN=1

    run_self_updating_tool CocoaPods pod update_cocoapods > "$FAKE_ROOT/out" 2>&1
    assert_equal 'CocoaPods (installed with Homebrew, which updates it)' "${SKIPPED[*]}" || return 1

    MACPORTS_PREFIX="$FAKE_ROOT/macports"
    make_fake_pod "$MACPORTS_PREFIX/bin/pod" "$MACPORTS_PREFIX/bin/ruby3.4" || return 1
    lookup_on_path() { [[ "$1" == pod ]] && printf '%s\n' "$MACPORTS_PREFIX/bin/pod"; }
    reset_task_lists
    run_self_updating_tool CocoaPods pod update_cocoapods > "$FAKE_ROOT/out" 2>&1
    assert_equal 'CocoaPods (installed with MacPorts, which updates it)' "${SKIPPED[*]}" || return 1
    assert_equal 0 "${#PLANNED[@]}"
}

run_test 'Homebrew is found off PATH on Apple silicon and Intel' test_homebrew_found_off_path_on_both_architectures
run_test 'macOS tools are attributed to their package manager' test_macos_tool_package_managers
run_test 'a second, unused Homebrew is named in the summary' test_second_homebrew_is_named_in_the_summary
run_test '--skip-self-updating-tools skips the tools' test_skip_self_updating_tools_option
run_test 'a CocoaPods user gem updates with its own Ruby' test_cocoapods_user_gem_updates_with_its_own_ruby
run_test 'CocoaPods in a Ruby the caller owns updates in place' test_cocoapods_in_a_ruby_the_caller_owns_updates_in_place
run_test 'CocoaPods behind a version manager shim updates its target' test_cocoapods_behind_a_version_manager_shim_updates_its_target
run_test 'CocoaPods installed for every user is never elevated' test_cocoapods_for_every_user_is_never_elevated
run_test 'CocoaPods without a Ruby on its first line fails clearly' test_cocoapods_without_a_ruby_fails_clearly
run_test 'CocoaPods from Homebrew or MacPorts is left to them' test_cocoapods_from_homebrew_or_macports_is_left_to_them
run_self_updating_tool_tests

finish_tests
