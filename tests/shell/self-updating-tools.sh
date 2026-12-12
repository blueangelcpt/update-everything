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
#
# No test runs a tool: each fake tool exits 99 if it is ever started, and every
# update is checked through the dry-run printer or a stand-in function.

# Keep every test away from the real tools on the machine running the suite.
# The original PATH lookup stays callable for the one test that checks it.
eval "original_$(declare -f lookup_on_path)"
lookup_on_path() { return 1; }
LOCAL_PREFIX=/nonexistent/update-everything-tests/local
HOME=/nonexistent/update-everything-tests/home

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
    make_fake_tool "$HOME/develop/flutter/bin/flutter" || return 1
    reset_task_lists; DRY_RUN=1

    run_self_updating_tools > "$FAKE_ROOT/out" 2>&1
    assert_contains "$(cat "$FAKE_ROOT/out")" "$(printf '%q' "$LOCAL_PREFIX/bin/composer") self-update --no-interaction" || return 1
    assert_contains "$(cat "$FAKE_ROOT/out")" "$(printf '%q' "$HOME/.local/bin/wp") cli update --yes" || return 1
    assert_contains "$(cat "$FAKE_ROOT/out")" "$(printf '%q' "$HOME/.local/bin/codex") update" || return 1
    assert_contains "$(cat "$FAKE_ROOT/out")" "$(printf '%q' "$HOME/develop/flutter/bin/flutter") upgrade" || return 1
    assert_not_contains "$(cat "$FAKE_ROOT/out")" 'sudo' || return 1
    assert_not_contains "$(cat "$FAKE_ROOT/out")" '--allow-root' || return 1
    assert_equal 'Composer|WP-CLI|Codex CLI|Flutter' "$(IFS='|'; printf '%s' "${PLANNED[*]}")" || return 1
    assert_equal 0 "${#FAILED[@]}" || return 1
    assert_equal 0 "${#SKIPPED[@]}"
}

test_absent_tools_are_recorded_as_skipped() {
    make_fake_tool_root || return 1
    reset_task_lists; DRY_RUN=1

    run_self_updating_tools > "$FAKE_ROOT/out" 2>&1
    assert_equal 'Composer|WP-CLI|Codex CLI|Flutter' "$(IFS='|'; printf '%s' "${SKIPPED[*]}")" || return 1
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
    make_fake_tool "$HOME/develop/flutter/bin/flutter" || return 1
    mock_root_owned_tools
    reset_task_lists; DRY_RUN=1

    run_self_updating_tools > "$FAKE_ROOT/out" 2>&1
    output="$(cat "$FAKE_ROOT/out")"
    assert_not_contains "$output" 'sudo' || return 1
    assert_contains "$output" 'is never run with administrator rights' || return 1
    assert_equal 'Codex CLI (exit 1)|Flutter (exit 1)' "$(IFS='|'; printf '%s' "${FAILED[*]}")"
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
}
