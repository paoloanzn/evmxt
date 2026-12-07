#!/bin/sh
set -eu

TEST_DIR=$(CDPATH='' cd "$(dirname "$0")" && pwd)
ROOT_DIR=$(CDPATH='' cd "$TEST_DIR/.." && pwd)
RUBY=${RUBY:-ruby}
START_DIR=$PWD

if [ -z "${EVMXT_BIN:-}" ]; then
    printf '%s\n' 'building evmxt'
    "$ROOT_DIR/build.sh"
    APP=$ROOT_DIR/build/evmxt
else
    case $EVMXT_BIN in /*) APP=$EVMXT_BIN ;; *) APP=$PWD/$EVMXT_BIN ;; esac
fi
[ -f "$APP" ] && [ -x "$APP" ] || { printf 'not an executable: %s\n' "$APP" >&2; exit 1; }

if [ -n "${EVMXT_TEST_WORKDIR:-}" ]; then
    mkdir -p "$EVMXT_TEST_WORKDIR"
    TEST_WORKDIR=$(mktemp -d "$EVMXT_TEST_WORKDIR/run.XXXXXX")
else
    TEST_WORKDIR=$(mktemp -d "${TMPDIR:-/tmp}/evmxt-tests.XXXXXX")
fi
TEST_WORKDIR=$(CDPATH='' cd "$TEST_WORKDIR" && pwd)
app_pid=
mock_pid=
cleanup() {
    for pid in "$app_pid" "$mock_pid"; do
        if [ -n "$pid" ]; then kill -KILL "$pid" 2>/dev/null || :; wait "$pid" 2>/dev/null || :; fi
    done
    if [ "${EVMXT_TEST_KEEP:-0}" = 1 ] || [ -n "${EVMXT_TEST_WORKDIR:-}" ]; then
        printf 'kept test workdir: %s\n' "$TEST_WORKDIR"
    else
        rm -rf "$TEST_WORKDIR"
    fi
}
trap cleanup 0
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

tests_run=0
tests_failed=0

# Each case writes its startup files in the same directory evmxt will use.
test_case() {
    desc=$1
    case_id=$(printf '%03d' "$((tests_run + 1))")
    mkdir "$TEST_WORKDIR/$case_id"
    cd "$TEST_WORKDIR/$case_id"
    ln -s "$ROOT_DIR/lua-lib" lua-lib
    ln -s "$TEST_DIR/fixture.lua" fixture.lua
    printf '%s\n' 'global_config = {rpc_url = os.getenv("RPC_URL") or ""}' > config.lua
    printf '# %s\n' "$desc"
}

run_evmxt() {
    endpoint=
    if [ -n "$1" ]; then
        mkfifo ready finished || return 98
        "$RUBY" "$TEST_DIR/mock-rpc.rb" "$1" < finished > ready 2> server.stderr &
        mock_pid=$!
        exec 4> finished
        if ! IFS= read -r endpoint < ready; then
            exec 4>&-
            wait "$mock_pid" || :
            mock_pid=
            cat server.stderr >&2
            return 98
        fi
    fi

    env -i PATH=/usr/bin:/bin LC_ALL=C NO_PROXY='*' RPC_URL="$endpoint" "$APP" 4>&- </dev/null > actual.out 2> actual.err &
    app_pid=$!
    deadline=$(( $(date +%s) + 10 ))
    while kill -0 "$app_pid" 2>/dev/null; do
        if [ "$(date +%s)" -ge "$deadline" ]; then
            printf 'evmxt did not finish within 10 seconds\n' >&2
            kill -KILL "$app_pid" 2>/dev/null || :
            break
        fi
        sleep 0.02
    done
    status=0
    wait "$app_pid" 2>/dev/null || status=$?
    app_pid=

    if [ -n "$mock_pid" ]; then
        exec 4>&-  # EOF tells the node to check for missing requests.
        if ! wait "$mock_pid"; then cat server.stderr >&2; status=98; fi
        mock_pid=
    fi
    return "$status"
}

report_difference() {
    printf '%s differs:\n' "$1"
    diff -u "$2" "$3" || :
}

# Expected stdout comes from stdin and expected stderr from fd 3.
expect_evmxt() {
    tests_run=$((tests_run + 1))
    expected_status=$1
    cat > expected.out
    cat <&3 > expected.err
    : > actual.out
    : > actual.err
    actual_status=0
    run_evmxt "${2:-}" </dev/null || actual_status=$?
    failed=0
    if [ "$actual_status" -ne "$expected_status" ]; then
        printf 'exit status differs: expected %s, actual %s\n' "$expected_status" "$actual_status"
        failed=1
    fi
    if ! cmp -s expected.out actual.out; then
        report_difference stdout expected.out actual.out
        failed=1
    fi
    if ! cmp -s expected.err actual.err; then
        report_difference stderr expected.err actual.err
        failed=1
    fi
    if [ "$failed" -eq 0 ]; then
        printf 'ok %s - %s\n' "$case_id" "$desc"
    else
        tests_failed=$((tests_failed + 1))
        printf 'not ok %s - %s\n' "$case_id" "$desc"
    fi
}

if [ "$#" -eq 0 ]; then set -- "$TEST_DIR"/[0-9][0-9][0-9]-*.sh; fi
for test_file do
    case $test_file in /*) ;; *) test_file=$START_DIR/$test_file ;; esac
    [ -f "$test_file" ] || { printf 'missing test file: %s\n' "$test_file" >&2; exit 1; }
    . "$test_file"
done
printf '%s tests, %s failures\n' "$tests_run" "$tests_failed"
[ "$tests_run" -gt 0 ] && [ "$tests_failed" -eq 0 ]
