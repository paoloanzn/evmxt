#!/bin/sh
# Tests for the stx kernel. See tests/TESTS.md.
# Run all numbered files, or pass one tests/NNN-name.sh.
set -eu
export LC_ALL=C

die() { printf '%s\n' "$*" >&2; exit 1; }
test_dir=$(CDPATH='' cd -- "$(dirname "$0")" && pwd -P)
ROOT_DIR=$(CDPATH='' cd -- "$test_dir/.." && pwd -P)

# Build the kernel, with the headless UI backend (see 007-ui.sh), unless APP
# names an already built one.
# Cases load lua-lib from the checkout, so `zig build` also builds its extensions.
if [ -z "${APP:-}" ]; then
    (cd "$ROOT_DIR" && zig build -Dui=headless >&2) || die 'Build failed.'
    APP=$ROOT_DIR/zig-out/bin/stx
fi
case $APP in /*) ;; *) die 'Set APP to the absolute path of the executable under test.' ;; esac
if [ ! -f "$APP" ] || [ ! -x "$APP" ]; then die "Not an executable: $APP"; fi
[ -f "$ROOT_DIR/lua-lib/extensions/extensions.so" ] ||
    die 'Missing lua-lib/extensions/extensions.so: run zig build.'
command -v ruby > /dev/null || die 'ruby is required for tests/mock-rpc.rb.'
# shellcheck disable=SC2034 # Used by the sourced case files.
MOCK_RPC=$test_dir/mock-rpc.rb

case $# in
    0) set -- "$test_dir"/[0-9][0-9][0-9]-*.sh ;;
    1) name=${1##*/}
       case $1 in "$name"|"tests/$name"|"$test_dir/$name") ;; *) die "Not a file in tests/: $1" ;; esac
       case $name in [0-9][0-9][0-9]-*.sh) ;; *) die "Not a numbered test: $name" ;; esac
       set -- "$test_dir/$name" ;;
    *) die 'Usage: sh tests/run.sh [tests/NNN-name.sh]' ;;
esac
[ -f "$1" ] || die "No numbered test file matched: $1"

tmp_parent=$(CDPATH='' cd -- "${TMPDIR:-/tmp}" && pwd -P)
run_dir=$(mktemp -d "$tmp_parent/stx-tests.XXXXXXXX")
readonly run_dir
trap 'rm -rf "$run_dir"' 0
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

expect_process() {
    label=$1 expected_status=$2
    shift 2
    printf '# %s\n' "$label"
    printf '  $'; printf ' [%s]' "$@"; printf '\n'
    cat > "$capture/stdout.expected"
    cat <&3 > "$capture/stderr.expected"
    # Open stdin before running the command, so a missing fixture is a harness error.
    exec 4< "${CASE_STDIN:-/dev/null}"
    actual_status=0
    env -i PATH="$PATH" HOME="$case_dir/home" TMPDIR="$case_dir/tmp" LC_ALL=C TZ=UTC \
        "$@" <&4 4<&- 3<&- > "$capture/stdout.actual" 2> "$capture/stderr.actual" || actual_status=$?
    exec 4<&-
    mismatch=0
    if [ "$actual_status" != "$expected_status" ]; then
        printf '  status: expected %s, got %s\n' "$expected_status" "$actual_status" >&2
        mismatch=1
    fi
    for stream in stdout stderr; do
        if ! cmp -s "$capture/$stream.expected" "$capture/$stream.actual"; then
            printf '  %s differs:\n' "$stream" >&2
            diff -u "$capture/$stream.expected" "$capture/$stream.actual" >&2 || :
            mismatch=1
        fi
    done
    [ "$mismatch" -eq 0 ] || die "FAIL: $label"
    cases_run=$((cases_run + 1))
}

for test_file do
    (
        case_dir=$run_dir/${test_file##*/}
        TEST_PROJECT=$case_dir/project
        capture=$case_dir/capture
        mkdir -p "$TEST_PROJECT" "$case_dir/home" "$case_dir/tmp" "$capture"
        cd "$TEST_PROJECT"
        # The kernel reads config.lua and program.lua from its working directory.
        # Programs reach lua-lib and plugins through Lua's default ./?.lua
        # search path.
        cp -R "$ROOT_DIR/lua-lib" lua-lib
        cp -R "$ROOT_DIR/plugins" plugins
        # One mock node answers every chain's requests.
        printf '%s\n' 'local rpc_url = os.getenv("RPC_URL")' \
            'global_config = { evm = { rpc_url = rpc_url }, solana = { rpc_url = rpc_url },' \
            '    hyperliquid = { ws_url = os.getenv("WS_URL") } }' > config.lua
        cases_run=0
        # shellcheck source=/dev/null # Case files are linted on their own.
        . "$test_file"
        [ "$cases_run" -gt 0 ] || die "No cases ran in $test_file"
        printf 'ok: %s (%s cases)\n' "${test_file##*/}" "$cases_run"
    )
done
