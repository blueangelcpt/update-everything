# shellcheck shell=bash
# The stand-in functions here are called indirectly by the script under test,
# and the variables they set are read by it, which ShellCheck cannot see from
# this file alone.
# shellcheck disable=SC2034,SC2317
#
# Tests of the self-updating tools (Composer, WP-CLI, Codex CLI and Flutter),
# shared by the Linux and macOS suites. The suite that sources this file has
# already sourced its script, and defines:
#
#   set_fake_homebrew_prefix DIR   point the script's Homebrew prefix at DIR
#   PLATFORM_ONLY_TOOLS            the platform's own tools, each followed by
#                                  "|", which it runs after Flutter
#
# No test runs a tool: each fake tool exits 99 if it is ever started, and every
# update is checked through the dry-run printer or a stand-in function.

# Keep every test away from the real tools on the machine running the suite.
# The original PATH lookup stays callable for the one test that checks it.
eval "original_$(declare -f lookup_on_path)"
lookup_on_path() { return 1; }
LOCAL_PREFIX=/nonexistent/update-everything-tests/local
HOME=/nonexistent/update-everything-tests/home
unset ANDROID_HOME ANDROID_SDK_ROOT CARGO_HOME

# Create a temporary root, removed when the test's subshell exits, holding an
# empty local prefix and home directory, and point the script at them.
make_fake_tool_root() {
    # Resolved, because macOS reaches its temporary directory through a link
    # and the script reports resolved paths.
    FAKE_ROOT="$(mktemp -d)" || return 1
    FAKE_ROOT="$(cd -P "$FAKE_ROOT" && pwd)" || return 1
    # Expanded now on purpose: the directory is fixed for this subshell.
    # shellcheck disable=SC2064
    trap "rm -rf '$FAKE_ROOT'" EXIT
    LOCAL_PREFIX="$FAKE_ROOT/local prefix"
    HOME="$FAKE_ROOT/home"
    mkdir -p "$LOCAL_PREFIX/bin" "$HOME" || return 1
}

# make_fake_tool path
make_fake_tool() {
    mkdir -p "${1%/*}" &&
    printf '#!/bin/sh\nexit 99\n' > "$1" &&
    chmod +x "$1"
}

reset_task_lists() {
    FAILED=(); SUCCEEDED=(); SKIPPED=(); PLANNED=(); HELD_BACK=()
}

test_find_tool_prefers_path_then_candidates() {
    local found
    make_fake_tool_root || return 1
    make_fake_tool "$FAKE_ROOT/on path/composer" || return 1
    make_fake_tool "$LOCAL_PREFIX/bin/composer" || return 1
    printf 'not a program\n' > "$HOME/composer"

    # The real lookup finds a command on PATH and gives its absolute path.
    found="$(PATH="$FAKE_ROOT/on path" original_lookup_on_path composer)" || return 1
    assert_equal "$FAKE_ROOT/on path/composer" "$found" || return 1
    if PATH="$FAKE_ROOT/empty" original_lookup_on_path composer >/dev/null; then
        fail 'lookup_on_path found a command that is not on PATH'
        return 1
    fi

    lookup_on_path() { [[ "$1" == composer ]] && printf '%s\n' "$FAKE_ROOT/on path/composer"; }
    found="$(find_tool composer "$LOCAL_PREFIX/bin/composer")" || return 1
    assert_equal "$FAKE_ROOT/on path/composer" "$found" || return 1

    # Off PATH, the first executable candidate wins; empty candidates and a
    # file that is not executable are passed over.
    lookup_on_path() { return 1; }
    found="$(find_tool composer '' "$HOME/composer" "$LOCAL_PREFIX/bin/composer")" || return 1
    assert_equal "$LOCAL_PREFIX/bin/composer" "$found" || return 1

    if find_tool composer '' "$HOME/composer" >/dev/null; then
        fail 'find_tool accepted a file that is not executable'
        return 1
    fi
}

test_resolve_path_follows_links() {
    local resolved
    make_fake_tool_root || return 1
    make_fake_tool "$FAKE_ROOT/releases/1.0/bin/codex" || return 1
    ln -s releases/1.0 "$FAKE_ROOT/current" || return 1
    mkdir -p "$HOME/.local/bin" || return 1
    ln -s "$FAKE_ROOT/current/bin/codex" "$HOME/.local/bin/codex" || return 1

    resolved="$(resolve_path "$HOME/.local/bin/codex")" || return 1
    assert_equal "$(cd -P "$FAKE_ROOT" && pwd)/releases/1.0/bin/codex" "$resolved" || return 1

    resolved="$(resolve_path "$FAKE_ROOT/releases/1.0/bin/codex")" || return 1
    assert_equal "$(cd -P "$FAKE_ROOT" && pwd)/releases/1.0/bin/codex" "$resolved"
}

test_ownership_checks_use_the_real_file_system() {
    local env_path
    make_fake_tool_root || return 1
    make_fake_tool "$LOCAL_PREFIX/bin/codex" || return 1

    tool_is_writable "$LOCAL_PREFIX/bin/codex" || return 1
    if tool_is_root_owned "$LOCAL_PREFIX/bin/codex"; then
        fail 'a file the caller owns was treated as root-owned'
        return 1
    fi

    # env is a root-owned file in a root-owned directory on every Linux and
    # macOS system, and the suite never runs as root.
    env_path="$(resolve_path "$(find_system_command env)")" || return 1
    tool_is_root_owned "$env_path" || return 1

    # A root-owned file in a root-owned directory is still refused when a
    # directory further up can be renamed by the caller.
    chmod a-w "$LOCAL_PREFIX/bin/codex" "$LOCAL_PREFIX/bin" || return 1
    owned_by_root_and_not_world_writable() { return 0; }
    if tool_is_root_owned "$LOCAL_PREFIX/bin/codex"; then
        chmod u+w "$LOCAL_PREFIX/bin"
        fail 'a tool below a directory the caller can write was treated as root-owned'
        return 1
    fi
    chmod u+w "$LOCAL_PREFIX/bin"
    if tool_is_writable "$env_path"; then
        fail "$env_path was treated as writable by the caller"
        return 1
    fi
}

test_writable_tools_update_themselves_as_the_caller() {
    make_fake_tool_root || return 1
    make_fake_tool "$LOCAL_PREFIX/bin/composer" || return 1
    make_fake_tool "$HOME/.local/bin/wp" || return 1
    make_fake_tool "$HOME/.local/bin/codex" || return 1
    make_fake_tool "$HOME/.local/bin/claude" || return 1
    make_fake_tool "$HOME/.cargo/bin/rustup" || return 1
    make_fake_tool "$HOME/develop/flutter/bin/flutter" || return 1
    reset_task_lists; DRY_RUN=1

    run_self_updating_tools > "$FAKE_ROOT/out" 2>&1
    assert_contains "$(cat "$FAKE_ROOT/out")" "$(printf '%q' "$LOCAL_PREFIX/bin/composer") self-update --no-interaction" || return 1
    assert_contains "$(cat "$FAKE_ROOT/out")" "$(printf '%q' "$HOME/.local/bin/claude") update" || return 1
    assert_contains "$(cat "$FAKE_ROOT/out")" "$(printf '%q' "$HOME/.cargo/bin/rustup") update"$'\n' || return 1
    assert_contains "$(cat "$FAKE_ROOT/out")" "$(printf '%q' "$HOME/.local/bin/wp") cli update --yes" || return 1
    assert_contains "$(cat "$FAKE_ROOT/out")" "$(printf '%q' "$HOME/.local/bin/codex") update" || return 1
    assert_contains "$(cat "$FAKE_ROOT/out")" "$(printf '%q' "$HOME/develop/flutter/bin/flutter") upgrade" || return 1
    assert_not_contains "$(cat "$FAKE_ROOT/out")" 'sudo' || return 1
    assert_not_contains "$(cat "$FAKE_ROOT/out")" '--allow-root' || return 1
    assert_equal 'Composer|WP-CLI|Codex CLI|Claude Code|Rust toolchains (rustup)|Flutter' "$(IFS='|'; printf '%s' "${PLANNED[*]}")" || return 1
    assert_equal 0 "${#FAILED[@]}" || return 1
    assert_equal "${PLATFORM_ONLY_TOOLS}Android SDK packages" "$(IFS='|'; printf '%s' "${SKIPPED[*]}")"
}

test_absent_tools_are_recorded_as_skipped() {
    make_fake_tool_root || return 1
    reset_task_lists; DRY_RUN=1

    run_self_updating_tools > "$FAKE_ROOT/out" 2>&1
    assert_equal "Composer|WP-CLI|Codex CLI|Claude Code|Rust toolchains (rustup)|Flutter|${PLATFORM_ONLY_TOOLS}Android SDK packages" "$(IFS='|'; printf '%s' "${SKIPPED[*]}")" || return 1
    assert_equal 0 "${#PLANNED[@]}"
}

test_tools_from_homebrew_are_left_to_it() {
    make_fake_tool_root || return 1
    make_fake_tool "$FAKE_ROOT/homebrew/Cellar/composer/2.8/bin/composer" || return 1
    ln -s "$FAKE_ROOT/homebrew/Cellar/composer/2.8/bin/composer" "$LOCAL_PREFIX/bin/composer" || return 1
    # The prefix as a resolved path, as on macOS, where /var is a link.
    set_fake_homebrew_prefix "$(cd -P "$FAKE_ROOT" && pwd)/homebrew"
    reset_task_lists; DRY_RUN=1

    run_self_updating_tools > "$FAKE_ROOT/out" 2>&1
    assert_not_contains "$(cat "$FAKE_ROOT/out")" 'self-update' || return 1
    assert_contains "${SKIPPED[0]}" 'Composer (installed with Homebrew, which updates it)'
}

test_a_cask_linking_its_files_elsewhere_is_left_to_homebrew() {
    make_fake_tool_root || return 1
    # The Flutter cask's layout: bin/flutter links into the Caskroom, whose
    # flutter directory is itself a link to the SDK in share/.
    set_fake_homebrew_prefix "$FAKE_ROOT/homebrew"
    make_fake_tool "$FAKE_ROOT/homebrew/share/flutter/bin/flutter" || return 1
    mkdir -p "$FAKE_ROOT/homebrew/Caskroom/flutter/1" "$FAKE_ROOT/homebrew/bin" || return 1
    ln -s "$FAKE_ROOT/homebrew/share/flutter" "$FAKE_ROOT/homebrew/Caskroom/flutter/1/flutter" || return 1
    ln -s ../Caskroom/flutter/1/flutter/bin/flutter "$FAKE_ROOT/homebrew/bin/flutter" || return 1
    # Outside the prefix the share directory stands for any location that is
    # not Homebrew's own, as /usr/local/share is on an Intel Mac.
    mv "$FAKE_ROOT/homebrew/share" "$FAKE_ROOT/share" || return 1
    ln -sfn "$FAKE_ROOT/share/flutter" "$FAKE_ROOT/homebrew/Caskroom/flutter/1/flutter" || return 1
    lookup_on_path() { [[ "$1" == flutter ]] && printf '%s\n' "$FAKE_ROOT/homebrew/bin/flutter"; }
    reset_task_lists; DRY_RUN=1

    run_self_updating_tool Flutter flutter update_flutter > "$FAKE_ROOT/out" 2>&1
    assert_not_contains "$(cat "$FAKE_ROOT/out")" 'upgrade' || return 1
    assert_equal 'Flutter (installed with Homebrew, which updates it)' "${SKIPPED[0]}"
}

# Elevation is decided by the file system; these stand-ins put the tools in the
# root-owned case without needing root-owned files.
mock_root_owned_tools() {
    tool_is_writable() { return 1; }
    tool_is_root_owned() { return 0; }
    have_system_command() { [[ "$1" == php ]]; }
    find_system_command() { printf '/usr/bin/%s\n' "$1"; }
    PRIVILEGE_TOOL=/usr/bin/sudo
}

test_root_owned_php_tools_update_through_sudo() {
    local output
    make_fake_tool_root || return 1
    make_fake_tool "$LOCAL_PREFIX/bin/composer" || return 1
    make_fake_tool "$LOCAL_PREFIX/bin/wp" || return 1
    mock_root_owned_tools
    reset_task_lists; DRY_RUN=1

    run_self_updating_tools > "$FAKE_ROOT/out" 2>&1
    output="$(cat "$FAKE_ROOT/out")"
    assert_contains "$output" "/usr/bin/sudo /usr/bin/env PATH=$(printf '%q' "$SYSTEM_COMMAND_PATH") COMPOSER_ALLOW_SUPERUSER=1 $(printf '%q' "$LOCAL_PREFIX/bin/composer") self-update --no-interaction" || return 1
    assert_contains "$output" "/usr/bin/sudo /usr/bin/env PATH=$(printf '%q' "$SYSTEM_COMMAND_PATH") $(printf '%q' "$LOCAL_PREFIX/bin/wp") cli update --yes --allow-root" || return 1
    assert_equal 'Composer|WP-CLI' "$(IFS='|'; printf '%s' "${PLANNED[*]}")" || return 1

    # Without a PHP in the trusted system directories nothing is elevated.
    have_system_command() { return 1; }
    reset_task_lists
    run_self_updating_tools > "$FAKE_ROOT/out" 2>&1
    output="$(cat "$FAKE_ROOT/out")"
    assert_contains "$output" 'no PHP is installed in a trusted system directory' || return 1
    assert_not_contains "$output" 'sudo' || return 1
    assert_equal 2 "${#FAILED[@]}"
}

test_codex_and_flutter_are_never_elevated() {
    local output
    make_fake_tool_root || return 1
    make_fake_tool "$HOME/.local/bin/codex" || return 1
    make_fake_tool "$HOME/.local/bin/claude" || return 1
    make_fake_tool "$HOME/develop/flutter/bin/flutter" || return 1
    mock_root_owned_tools
    reset_task_lists; DRY_RUN=1

    run_self_updating_tools > "$FAKE_ROOT/out" 2>&1
    output="$(cat "$FAKE_ROOT/out")"
    assert_not_contains "$output" 'sudo' || return 1
    assert_contains "$output" 'is never run with administrator rights' || return 1
    assert_equal 'Codex CLI (exit 1)|Claude Code (exit 1)|Flutter (exit 1)' "$(IFS='|'; printf '%s' "${FAILED[*]}")"
}

test_rustup_updates_toolchains_however_it_was_installed() {
    local output
    make_fake_tool_root || return 1
    reset_task_lists; DRY_RUN=1

    # A rustup the caller owns updates itself and the toolchains.
    make_fake_tool "$HOME/.cargo/bin/rustup" || return 1
    run_found_tool include-managed Rust rustup update_rustup "$HOME/.cargo/bin/rustup" > "$FAKE_ROOT/out" 2>&1
    output="$(cat "$FAKE_ROOT/out")"
    assert_contains "$output" "$(printf '%q' "$HOME/.cargo/bin/rustup") update"$'\n' || return 1
    assert_not_contains "$output" '--no-self-update' || return 1

    # One a package manager installed leaves rustup itself to that manager.
    rm -rf "$HOME/.cargo"
    set_fake_homebrew_prefix "$FAKE_ROOT/homebrew"
    make_fake_tool "$FAKE_ROOT/homebrew/bin/rustup" || return 1
    run_found_tool include-managed Rust rustup update_rustup "$FAKE_ROOT/homebrew/bin/rustup" > "$FAKE_ROOT/out" 2>&1
    assert_contains "$(cat "$FAKE_ROOT/out")" "$(printf '%q' "$FAKE_ROOT/homebrew/bin/rustup") update --no-self-update" || return 1

    # So does one the caller cannot write; it is never elevated.
    tool_is_writable() { return 1; }
    make_fake_tool "$LOCAL_PREFIX/bin/rustup" || return 1
    run_found_tool include-managed Rust rustup update_rustup "$LOCAL_PREFIX/bin/rustup" > "$FAKE_ROOT/out" 2>&1
    output="$(cat "$FAKE_ROOT/out")"
    assert_contains "$output" "$(printf '%q' "$LOCAL_PREFIX/bin/rustup") update --no-self-update" || return 1
    assert_not_contains "$output" 'sudo' || return 1
    assert_equal 'Rust|Rust|Rust' "$(IFS='|'; printf '%s' "${PLANNED[*]}")"
}

# make_fake_sdk directory [with-sdkmanager]
make_fake_sdk() {
    mkdir -p "$1/platform-tools" || return 1
    if [[ -n "${2:-}" ]]; then
        make_fake_tool "$1/cmdline-tools/latest/bin/sdkmanager" || return 1
    fi
}

test_android_sdk_directories_are_updated_once_each() {
    local output own
    make_fake_tool_root || return 1
    reset_task_lists; DRY_RUN=1
    make_fake_sdk "$FAKE_ROOT/sdk one" own || return 1
    make_fake_sdk "$FAKE_ROOT/sdk two" || return 1
    # A directory holding only the command-line tools has nothing to update.
    mkdir -p "$FAKE_ROOT/tools only/cmdline-tools/latest/bin" || return 1
    ln -s "$FAKE_ROOT/sdk one" "$FAKE_ROOT/sdk link" || return 1
    make_fake_tool "$FAKE_ROOT/path/sdkmanager" || return 1
    lookup_on_path() { [[ "$1" == sdkmanager ]] && printf '%s\n' "$FAKE_ROOT/path/sdkmanager"; }

    run_android_sdk_updates "" "$FAKE_ROOT/sdk one" "$FAKE_ROOT/sdk link" \
        "$FAKE_ROOT/tools only" "$FAKE_ROOT/missing" "$FAKE_ROOT/sdk two" > "$FAKE_ROOT/out" 2>&1
    output="$(cat "$FAKE_ROOT/out")"
    own="$FAKE_ROOT/sdk one/cmdline-tools/latest/bin/sdkmanager"
    # Each SDK uses its own sdkmanager where it has one, and the one on PATH
    # otherwise; a link to an SDK already seen is not updated twice.
    assert_contains "$output" "$(printf '%q' "$own") $(printf '%q' "--sdk_root=$FAKE_ROOT/sdk one") --update" || return 1
    assert_contains "$output" "$(printf '%q' "$FAKE_ROOT/path/sdkmanager") $(printf '%q' "--sdk_root=$FAKE_ROOT/sdk two") --update" || return 1
    assert_equal "Android SDK packages ($FAKE_ROOT/sdk one)|Android SDK packages ($FAKE_ROOT/sdk two)" \
        "$(IFS='|'; printf '%s' "${PLANNED[*]}")" || return 1
    assert_equal 0 "${#SKIPPED[@]}" || return 1

    # No sdkmanager anywhere fails that SDK rather than skipping it silently.
    lookup_on_path() { return 1; }
    reset_task_lists
    run_android_sdk_updates "$FAKE_ROOT/sdk two" > "$FAKE_ROOT/out" 2>&1
    assert_contains "$(cat "$FAKE_ROOT/out")" 'no sdkmanager was found' || return 1
    assert_equal 1 "${#FAILED[@]}" || return 1

    # An SDK the caller cannot write is never updated with administrator rights.
    reset_task_lists
    chmod a-w "$FAKE_ROOT/sdk one" || return 1
    run_android_sdk_updates "$FAKE_ROOT/sdk one" > "$FAKE_ROOT/out" 2>&1
    chmod u+w "$FAKE_ROOT/sdk one"
    output="$(cat "$FAKE_ROOT/out")"
    assert_contains "$output" 'is never updated with administrator rights' || return 1
    assert_not_contains "$output" '--update' || return 1

    reset_task_lists
    run_android_sdk_updates "" "$FAKE_ROOT/tools only" > "$FAKE_ROOT/out" 2>&1
    assert_equal 'Android SDK packages' "$(IFS='|'; printf '%s' "${SKIPPED[*]}")"
}

test_homebrew_prefix_in_use_is_read_from_brew() {
    make_fake_tool_root || return 1
    # Intel and Linux: bin/brew links to Homebrew/bin/brew.
    make_fake_tool "$FAKE_ROOT/intel/Homebrew/bin/brew" || return 1
    mkdir -p "$FAKE_ROOT/intel/bin" || return 1
    ln -s ../Homebrew/bin/brew "$FAKE_ROOT/intel/bin/brew" || return 1
    set_homebrew_prefix_in_use "$FAKE_ROOT/intel/bin/brew"
    assert_equal "$FAKE_ROOT/intel" "$HOMEBREW_PREFIX_IN_USE" || return 1

    # Apple silicon: the prefix is the repository, and bin/brew is a file.
    make_fake_tool "$FAKE_ROOT/silicon/bin/brew" || return 1
    set_homebrew_prefix_in_use "$FAKE_ROOT/silicon/bin/brew"
    assert_equal "$FAKE_ROOT/silicon" "$HOMEBREW_PREFIX_IN_USE" || return 1

    homebrew_owns "$FAKE_ROOT/silicon/Cellar/x/1/bin/x" || return 1
    if homebrew_owns "$FAKE_ROOT/intel/Cellar/x/1/bin/x"; then
        fail 'a file of a Homebrew not in use was treated as managed'
        return 1
    fi
}

test_tools_neither_writable_nor_root_owned_fail() {
    local output
    make_fake_tool_root || return 1
    make_fake_tool "$LOCAL_PREFIX/bin/wp" || return 1
    tool_is_writable() { return 1; }
    tool_is_root_owned() { return 1; }
    # A directory root controls all the way up gets the chown hint.
    root_controls_path() { [[ "$1" == "$LOCAL_PREFIX/bin" ]]; }
    chmod a-w "$LOCAL_PREFIX/bin" || return 1
    reset_task_lists; DRY_RUN=1

    run_self_updating_tools > "$FAKE_ROOT/out" 2>&1
    chmod u+w "$LOCAL_PREFIX/bin"
    output="$(cat "$FAKE_ROOT/out")"
    assert_contains "$output" "sudo chown 0:0 $LOCAL_PREFIX/bin/wp && sudo chmod go-w $LOCAL_PREFIX/bin/wp" || return 1
    assert_contains "${FAILED[0]}" 'WP-CLI (exit 1)'
}

run_self_updating_tool_tests() {
    run_test 'find_tool prefers PATH, then executable candidates' test_find_tool_prefers_path_then_candidates
    run_test 'resolve_path follows relative and absolute links' test_resolve_path_follows_links
    run_test 'tool ownership checks read the real file system' test_ownership_checks_use_the_real_file_system
    run_test 'writable tools update themselves as the caller' test_writable_tools_update_themselves_as_the_caller
    run_test 'absent self-updating tools are recorded as skipped' test_absent_tools_are_recorded_as_skipped
    run_test 'a tool Homebrew installed is left to Homebrew' test_tools_from_homebrew_are_left_to_it
    run_test 'root-owned Composer and WP-CLI update through sudo' test_root_owned_php_tools_update_through_sudo
    run_test 'Codex CLI and Flutter are never elevated' test_codex_and_flutter_are_never_elevated
    run_test 'a tool neither writable nor root-owned fails' test_tools_neither_writable_nor_root_owned_fail
    run_test 'a cask that links its files elsewhere is left to Homebrew' test_a_cask_linking_its_files_elsewhere_is_left_to_homebrew
    run_test 'rustup updates toolchains however it was installed' test_rustup_updates_toolchains_however_it_was_installed
    run_test 'each Android SDK directory is updated once' test_android_sdk_directories_are_updated_once_each
    run_test 'the Homebrew in use is read from brew' test_homebrew_prefix_in_use_is_read_from_brew
}
