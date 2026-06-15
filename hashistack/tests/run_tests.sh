#!/usr/bin/env bash
# ============================================================================
# run_tests.sh — Main entry point for the HashiStack regression test suite
# ============================================================================
# Usage:
#   bash run_tests.sh                    # Run all suites
#   bash run_tests.sh 00                 # Run only 00_plain_deploy
#   bash run_tests.sh 01_tls             # Run only 01_tls_deploy
#   bash run_tests.sh "" local           # Run all suites in local mode
#   bash run_tests.sh "" ssh             # Run all suites via SSH
#   VERBOSE=1 bash run_tests.sh          # Verbose output
#
# Exit codes:
#   0 = All suites passed
#   1 = One or more suites failed
#   2 = Script error (missing files, bad arguments)
# ============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SUITES_DIR="$SCRIPT_DIR/suites"
TIMESTAMP=$(date +%Y%m%d_%H%M%S)
export REPORT_DIR="${REPORT_DIR:-$SCRIPT_DIR/reports/$TIMESTAMP}"
mkdir -p "$REPORT_DIR"

# --- Parse arguments ---
SUITE_FILTER="${1:-}"
EXEC_MODE_OVERRIDE="${2:-}"
VERBOSE="${VERBOSE:-0}"

# --- Color output ---
if [ -t 1 ]; then
    RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
    CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'
else
    RED=''; GREEN=''; YELLOW=''; CYAN=''; BOLD=''; NC=''
fi

# --- Usage ---
usage() {
    cat <<EOF
${BOLD}HashiStack Regression Test Suite${NC}

Usage: bash $0 [suite_filter] [exec_mode]

  suite_filter:  Run only suites matching prefix (e.g., "00", "01_tls")
                 Default: run all suites
  exec_mode:     local | ssh | vagrant
                 Default: auto-detect from suite config

Environment variables:
  VERBOSE=1      Enable verbose output
  REPORT_DIR     Override report output directory
  SSH_USER       SSH username (default: vagrant)
  SSH_OPTS       Additional SSH options

Examples:
  $0                          # Run all suites
  $0 00                       # Run only 00_plain_deploy
  $0 01_tls                   # Run only 01_tls_deploy
  $0 02                       # Run only 02_idempotent_rerun
  $0 03                       # Run only 03_dirty_state_recovery
  $0 "" ssh                   # Run all suites via SSH
  VERBOSE=1 $0 00             # Run plain deploy with verbose output

Available suites:
  00_plain_deploy             Fresh plain Consul deployment
  01_tls_deploy               Fresh TLS Consul deployment
  02_idempotent_rerun         Re-run without state corruption
  03_dirty_state_recovery     Recover from dirty/corrupt state
EOF
}

# Handle --help
if [ "${1:-}" = "--help" ] || [ "${1:-}" = "-h" ]; then
    usage
    exit 0
fi

# --- Banner ---
printf "${BOLD}============================================${NC}\n"
printf "${BOLD} HashiStack Regression Test Suite${NC}\n"
printf "${BOLD} $(date -u +%Y-%m-%dT%H:%M:%SZ)${NC}\n"
printf "${BOLD} Report dir: %s${NC}\n" "$REPORT_DIR"
printf "${BOLD}============================================${NC}\n\n"

# --- Discover suites ---
suite_files=()
if [ -d "$SUITES_DIR" ]; then
    while IFS= read -r -d '' f; do
        suite_files+=("$f")
    done < <(find "$SUITES_DIR" -name '*.sh' -type f -print0 | sort -z)
fi

if [ ${#suite_files[@]} -eq 0 ]; then
    printf "${RED}ERROR: No test suites found in %s${NC}\n" "$SUITES_DIR"
    exit 2
fi

# --- Run suites ---
total_suites=0
passed_suites=0
failed_suites=0
failed_list=()
overall_start=$(date +%s)

for suite_file in "${suite_files[@]}"; do
    suite_name=$(basename "$suite_file" .sh)

    # Apply filter
    if [ -n "$SUITE_FILTER" ] && [[ "$suite_name" != ${SUITE_FILTER}* ]]; then
        continue
    fi

    total_suites=$(( total_suites + 1 ))

    printf "${CYAN}>>> Running suite: %s${NC}\n" "$suite_name"

    # Override exec mode if specified
    if [ -n "$EXEC_MODE_OVERRIDE" ]; then
        export EXEC_MODE="$EXEC_MODE_OVERRIDE"
    fi

    # Run the suite
    suite_exit=0
    if [ "$VERBOSE" = "1" ]; then
        bash "$suite_file" || suite_exit=$?
    else
        bash "$suite_file" 2>&1 || suite_exit=$?
    fi

    if [ "$suite_exit" -eq 0 ]; then
        passed_suites=$(( passed_suites + 1 ))
        printf "${GREEN}<<< Suite %s: PASSED${NC}\n\n" "$suite_name"
    else
        failed_suites=$(( failed_suites + 1 ))
        failed_list+=("$suite_name")
        printf "${RED}<<< Suite %s: FAILED (exit=%d)${NC}\n\n" "$suite_name" "$suite_exit"
    fi
done

# --- Overall summary ---
overall_end=$(date +%s)
overall_duration=$(( overall_end - overall_start ))

printf "${BOLD}============================================${NC}\n"
printf "${BOLD} FINAL RESULTS${NC}\n"
printf "${BOLD}============================================${NC}\n"
printf "  Total suites:   %d\n" "$total_suites"
printf "  ${GREEN}Passed:         %d${NC}\n" "$passed_suites"
printf "  ${RED}Failed:         %d${NC}\n" "$failed_suites"
printf "  Duration:       %ds\n" "$overall_duration"
printf "  Reports:        %s\n" "$REPORT_DIR"
echo ""

# Write overall summary JSON
failed_json="[]"
if [ ${#failed_list[@]} -gt 0 ]; then
    failed_json="[$(printf '"%s",' "${failed_list[@]}" | sed 's/,$//')]"
fi

cat > "$REPORT_DIR/summary.json" <<EOJSON
{
  "timestamp": "$(date -u +%Y-%m-%dT%H:%M:%SZ)",
  "total_suites": $total_suites,
  "passed_suites": $passed_suites,
  "failed_suites": $failed_suites,
  "duration_secs": $overall_duration,
  "failed_list": $failed_json
}
EOJSON

if [ ${#failed_list[@]} -eq 0 ]; then
    printf "${GREEN}${BOLD} ALL SUITES PASSED${NC}\n"
    exit 0
else
    printf "${RED}${BOLD} FAILED SUITES:${NC}\n"
    for s in "${failed_list[@]}"; do
        printf "  ${RED}- %s${NC}\n" "$s"
    done
    echo ""
    printf "Check diagnostic files in: %s\n" "$REPORT_DIR"
    exit 1
fi
