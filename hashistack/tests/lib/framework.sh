#!/usr/bin/env bash
# ============================================================================
# framework.sh — Zero-dependency bash test framework
# ============================================================================
# Provides: suite_begin/end, describe/done_test, assertions, wait_for,
#           automatic diagnostic collection on failure, JSONL reporting.
#
# Usage:
#   source lib/framework.sh
#   suite_begin "my_suite"
#   describe "some check"
#     assert_equals "expected" "actual" "values match"
#   done_test
#   suite_end
# ============================================================================

set -o pipefail

# --- Color output (auto-detect terminal) ---
if [ -t 1 ]; then
    _FW_RED='\033[0;31m'
    _FW_GREEN='\033[0;32m'
    _FW_YELLOW='\033[0;33m'
    _FW_BLUE='\033[0;34m'
    _FW_CYAN='\033[0;36m'
    _FW_BOLD='\033[1m'
    _FW_NC='\033[0m'
else
    _FW_RED='' _FW_GREEN='' _FW_YELLOW='' _FW_BLUE=''
    _FW_CYAN='' _FW_BOLD='' _FW_NC=''
fi

# --- Internal state ---
_TEST_DIR=""
_CURRENT_TEST=""
_CURRENT_SUITE=""
_TEST_FAILED=0
_DIAG_COLLECTED=0
_SUITE_START_TIME=0
_TEST_START_TIME=0

# ============================================================================
# Suite lifecycle
# ============================================================================

suite_begin() {
    local suite_name="$1"
    _CURRENT_SUITE="$suite_name"
    _SUITE_START_TIME=$(date +%s)

    # Create temp directory for counters (subshell-safe)
    _TEST_DIR=$(mktemp -d "${TMPDIR:-/tmp}/hashistack-tests.XXXXXX")
    echo "0" > "$_TEST_DIR/pass_count"
    echo "0" > "$_TEST_DIR/fail_count"
    echo "0" > "$_TEST_DIR/skip_count"
    : > "$_TEST_DIR/failures.log"
    : > "$_TEST_DIR/test_log.jsonl"

    # Ensure report directory exists
    local report_dir="${REPORT_DIR:-$(dirname "${BASH_SOURCE[0]:-$0}")/../reports}"
    mkdir -p "$report_dir"

    printf "\n${_FW_BOLD}${_FW_CYAN}  ── Suite: %s ──${_FW_NC}\n" "$suite_name"
}

suite_end() {
    local end_time
    end_time=$(date +%s)
    local duration=$(( end_time - _SUITE_START_TIME ))

    local pass_count fail_count skip_count
    pass_count=$(cat "$_TEST_DIR/pass_count" 2>/dev/null || echo 0)
    fail_count=$(cat "$_TEST_DIR/fail_count" 2>/dev/null || echo 0)
    skip_count=$(cat "$_TEST_DIR/skip_count" 2>/dev/null || echo 0)

    local total=$(( pass_count + fail_count + skip_count ))

    printf "\n"
    printf "  ${_FW_BOLD}Results:${_FW_NC} "
    printf "${_FW_GREEN}%d passed${_FW_NC}, " "$pass_count"
    printf "${_FW_RED}%d failed${_FW_NC}, " "$fail_count"
    printf "${_FW_YELLOW}%d skipped${_FW_NC}" "$skip_count"
    printf "  (${duration}s)\n"

    # Write summary JSON
    local report_dir="${REPORT_DIR:-$(dirname "${BASH_SOURCE[0]:-$0}")/../reports}"
    local summary_file="$report_dir/summary_${_CURRENT_SUITE}_$(date +%Y%m%d_%H%M%S).json"
    cat > "$summary_file" <<EOJSON
{
  "suite": "$_CURRENT_SUITE",
  "timestamp": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "duration_secs": $duration,
  "total": $total,
  "passed": $pass_count,
  "failed": $fail_count,
  "skipped": $skip_count
}
EOJSON

    # Copy JSONL log to report dir
    if [ -s "$_TEST_DIR/test_log.jsonl" ]; then
        cp "$_TEST_DIR/test_log.jsonl" \
           "$report_dir/results_${_CURRENT_SUITE}_$(date +%Y%m%d_%H%M%S).jsonl"
    fi

    # Cleanup temp directory
    rm -rf "$_TEST_DIR"

    # Return exit code
    if [ "$fail_count" -gt 0 ]; then
        return 1
    fi
    return 0
}

# ============================================================================
# Test lifecycle
# ============================================================================

describe() {
    local test_name="$1"
    _CURRENT_TEST="$test_name"
    _TEST_FAILED=0
    _DIAG_COLLECTED=0
    _TEST_START_TIME=$(date +%s)
}

# Alias for BDD style
it() { describe "$@"; }

done_test() {
    local end_time
    end_time=$(date +%s)
    local duration_ms=$(( (end_time - _TEST_START_TIME) * 1000 ))

    local status
    if [ "$_TEST_FAILED" -eq 0 ]; then
        status="pass"
    else
        status="fail"
    fi

    # Write JSONL log entry (escape quotes in test name)
    local safe_name
    safe_name=$(echo "$_CURRENT_TEST" | sed 's/"/\\"/g')
    echo "{\"suite\":\"$_CURRENT_SUITE\",\"test\":\"$safe_name\",\"status\":\"$status\",\"duration_ms\":$duration_ms}" \
        >> "$_TEST_DIR/test_log.jsonl"
}

# ============================================================================
# Internal recording
# ============================================================================

_record_pass() {
    local msg="${1:-assertion passed}"
    local count
    count=$(cat "$_TEST_DIR/pass_count")
    echo $(( count + 1 )) > "$_TEST_DIR/pass_count"
    printf "  ${_FW_GREEN}PASS${_FW_NC} %s\n" "$msg"

    local safe_msg safe_test
    safe_msg=$(echo "$msg" | sed 's/"/\\"/g')
    safe_test=$(echo "$_CURRENT_TEST" | sed 's/"/\\"/g')
    echo "{\"test\":\"$safe_test\",\"status\":\"pass\",\"assertion\":\"$safe_msg\"}" \
        >> "$_TEST_DIR/test_log.jsonl"
}

_record_fail() {
    local msg="${1:-assertion failed}"
    local detail="${2:-}"
    _TEST_FAILED=1

    local count
    count=$(cat "$_TEST_DIR/fail_count")
    echo $(( count + 1 )) > "$_TEST_DIR/fail_count"

    printf "  ${_FW_RED}FAIL${_FW_NC} %s\n" "$msg"
    if [ -n "$detail" ]; then
        printf "       ${_FW_RED}%s${_FW_NC}\n" "$detail"
    fi

    echo "$_CURRENT_TEST | $msg | $detail" >> "$_TEST_DIR/failures.log"

    local safe_msg safe_detail safe_test
    safe_msg=$(echo "$msg" | sed 's/"/\\"/g')
    safe_detail=$(echo "$detail" | sed 's/"/\\"/g')
    safe_test=$(echo "$_CURRENT_TEST" | sed 's/"/\\"/g')
    echo "{\"test\":\"$safe_test\",\"status\":\"fail\",\"assertion\":\"$safe_msg\",\"detail\":\"$safe_detail\"}" \
        >> "$_TEST_DIR/test_log.jsonl"

    # Auto-collect diagnostics on first failure per test
    if [ "${_DIAG_COLLECTED:-0}" -eq 0 ]; then
        _DIAG_COLLECTED=1
        if type collect_diagnostics >/dev/null 2>&1; then
            collect_diagnostics "$_CURRENT_TEST"
        fi
    fi
}

_record_skip() {
    local reason="${1:-skipped}"
    local count
    count=$(cat "$_TEST_DIR/skip_count")
    echo $(( count + 1 )) > "$_TEST_DIR/skip_count"
    printf "  ${_FW_YELLOW}SKIP${_FW_NC} %s\n" "$reason"
}

# ============================================================================
# Assertions
# ============================================================================

assert_equals() {
    local expected="$1" actual="$2" msg="${3:-values should be equal}"
    if [ "$expected" = "$actual" ]; then
        _record_pass "$msg"
    else
        _record_fail "$msg" "expected='$expected' actual='$actual'"
    fi
}

assert_not_equals() {
    local unexpected="$1" actual="$2" msg="${3:-values should differ}"
    if [ "$unexpected" != "$actual" ]; then
        _record_pass "$msg"
    else
        _record_fail "$msg" "unexpected='$unexpected' actual='$actual' (should differ)"
    fi
}

assert_contains() {
    local haystack="$1" needle="$2" msg="${3:-should contain substring}"
    if echo "$haystack" | grep -qF -- "$needle" 2>/dev/null; then
        _record_pass "$msg"
    else
        local preview
        preview=$(echo "$haystack" | head -c 200)
        _record_fail "$msg" "needle='$needle' not found in: '${preview}...'"
    fi
}

assert_not_contains() {
    local haystack="$1" needle="$2" msg="${3:-should not contain substring}"
    if ! echo "$haystack" | grep -qF -- "$needle" 2>/dev/null; then
        _record_pass "$msg"
    else
        _record_fail "$msg" "needle='$needle' unexpectedly found"
    fi
}

assert_exit_code() {
    local expected="$1"; shift
    local actual_code=0
    "$@" >/dev/null 2>&1 || actual_code=$?
    local msg="${*:-command exit code} == $expected"
    if [ "$actual_code" -eq "$expected" ]; then
        _record_pass "$msg"
    else
        _record_fail "$msg" "expected_exit=$expected actual_exit=$actual_code"
    fi
}

assert_matches() {
    local string="$1" pattern="$2" msg="${3:-should match pattern}"
    if echo "$string" | grep -qE -- "$pattern" 2>/dev/null; then
        _record_pass "$msg"
    else
        _record_fail "$msg" "pattern='$pattern' not matched in: '$(echo "$string" | head -c 200)'"
    fi
}

assert_json_field() {
    local json="$1" jq_path="$2" expected="$3" msg="${4:-JSON field matches}"
    local actual
    actual=$(echo "$json" | jq -r "$jq_path" 2>/dev/null || echo "__JQ_ERROR__")
    if [ "$actual" = "$expected" ]; then
        _record_pass "$msg"
    else
        _record_fail "$msg" "jq_path='$jq_path' expected='$expected' actual='$actual'"
    fi
}

assert_port_open() {
    local host="$1" port="$2" msg="${3:-port $host:$port is open}"
    local timeout="${4:-3}"
    if timeout "$timeout" bash -c "echo >/dev/tcp/$host/$port" 2>/dev/null; then
        _record_pass "$msg"
    else
        _record_fail "$msg" "port $host:$port is CLOSED or unreachable"
    fi
}

assert_port_closed() {
    local host="$1" port="$2" msg="${3:-port $host:$port is closed}"
    if ! timeout 3 bash -c "echo >/dev/tcp/$host/$port" 2>/dev/null; then
        _record_pass "$msg"
    else
        _record_fail "$msg" "port $host:$port is unexpectedly OPEN"
    fi
}

assert_http_status() {
    local url="$1" expected_status="$2" msg="${3:-HTTP $url returns $expected_status}"
    local extra_headers="${4:-}"
    local curl_cmd="curl -s -o /dev/null -w '%{http_code}' --max-time 5"
    if [ -n "$extra_headers" ]; then
        curl_cmd="$curl_cmd --header '$extra_headers'"
    fi
    local actual_status
    actual_status=$(eval "$curl_cmd '$url'" 2>/dev/null || echo "000")
    actual_status=$(echo "$actual_status" | tr -d "'\"")
    if [ "$actual_status" = "$expected_status" ]; then
        _record_pass "$msg"
    else
        _record_fail "$msg" "expected_status=$expected_status actual_status=$actual_status"
    fi
}

assert_http_body_contains() {
    local url="$1" needle="$2" msg="${3:-HTTP body contains '$needle'}"
    local extra_headers="${4:-}"
    local curl_cmd="curl -sf --max-time 5"
    if [ -n "$extra_headers" ]; then
        curl_cmd="$curl_cmd --header '$extra_headers'"
    fi
    local body
    body=$(eval "$curl_cmd '$url'" 2>/dev/null || echo "")
    if echo "$body" | grep -qF -- "$needle" 2>/dev/null; then
        _record_pass "$msg"
    else
        local preview
        preview=$(echo "$body" | head -c 200)
        _record_fail "$msg" "needle='$needle' not found in response: '${preview}'"
    fi
}

assert_file_exists() {
    local path="$1" msg="${2:-file exists: $path}"
    if [ -e "$path" ]; then
        _record_pass "$msg"
    else
        _record_fail "$msg" "file not found: $path"
    fi
}

# ============================================================================
# Conditional skip
# ============================================================================

skip_if() {
    local condition="$1" reason="${2:-condition met}"
    if [ "$condition" -eq 0 ] 2>/dev/null; then
        _record_skip "$reason"
        return 1  # Signal to caller to skip remaining assertions
    fi
    return 0
}

# ============================================================================
# Retry/polling wrapper
# ============================================================================

wait_for() {
    local description="$1"
    local timeout_secs="$2"
    local interval_secs="$3"
    shift 3
    local cmd=("$@")

    local start_time elapsed exit_code=1
    start_time=$(date +%s)

    printf "  ${_FW_BLUE}WAIT${_FW_NC} %s (timeout: %ds)..." "$description" "$timeout_secs"

    while true; do
        elapsed=$(( $(date +%s) - start_time ))
        if [ "$elapsed" -ge "$timeout_secs" ]; then
            echo ""
            _record_fail "$description" "timed out after ${timeout_secs}s (last exit code: $exit_code)"
            return 1
        fi

        if "${cmd[@]}" >/dev/null 2>&1; then
            echo ""
            _record_pass "$description (${elapsed}s)"
            return 0
        fi

        printf "."
        sleep "$interval_secs"
    done
}
