# shellcheck shell=bash
# =============================================================================
# lib/common.sh - shared helpers for the HashiStack regression suite.
#
# Sourced by every validator / scenario. Provides:
#   - logging (colour when interactive, plain in CI)
#   - command presence checks
#   - async polling (wait_until)
#   - an HTTP wrapper that separates TRANSPORT failure from HTTP-level status
#   - JSON / Consul-member parsing with jq -> python3 -> grep fallbacks
#   - a diagnostics block printer
#   - result recording + a classified exit-code taxonomy
#
# This library never calls `set -e`; functions return status codes so the
# caller (an entry script that *does* `set -euo pipefail`) stays in control.
# =============================================================================

# ---- classified exit codes --------------------------------------------------
# Returned by validators/scenarios so automation can branch on the *kind* of
# failure, while the human-readable diagnosis is always printed too.
readonly EXIT_OK=0
readonly EXIT_FAIL=1            # generic / unclassified failure
readonly EXIT_PARTIAL_JOIN=10  # leader exists but fewer members alive than expected
readonly EXIT_STILL_STARTING=11 # no leader yet / cluster still converging
readonly EXIT_DIRTY_STATE=12   # leftover containers / data from a previous run
readonly EXIT_TLS_MISCONFIG=13 # false-positive guard tripped / mutual TLS not enforced
readonly EXIT_UNREACHABLE=14   # host/port not reachable at all
readonly EXIT_ACL=15           # ACL system not bootstrapped (token rejected)

FINAL_CODE="$EXIT_OK"

# Result accumulators (single-process arrays; safe within one entry script).
RESULT_NAMES=()
RESULT_STATES=()
RESULT_DETAILS=()
PASS_COUNT=0
FAIL_COUNT=0
WARN_COUNT=0

# ---- colour / logging -------------------------------------------------------
_color_setup() {
    if [ -n "${NO_COLOR:-}" ] || [ "${CI:-}" = "true" ] || [ ! -t 1 ]; then
        C_RESET=""; C_RED=""; C_GREEN=""; C_YELLOW=""; C_BLUE=""; C_BOLD=""
    else
        C_RESET=$'\033[0m'; C_RED=$'\033[31m'; C_GREEN=$'\033[32m'
        C_YELLOW=$'\033[33m'; C_BLUE=$'\033[34m'; C_BOLD=$'\033[1m'
    fi
}
_color_setup

log_step()  { printf '%s\n' "${C_BOLD}${C_BLUE}==> $*${C_RESET}" >&2; }
log_info()  { printf '%s\n' "    $*" >&2; }
log_ok()    { printf '%s\n' "${C_GREEN}[ OK ]${C_RESET} $*" >&2; }
log_warn()  { printf '%s\n' "${C_YELLOW}[WARN]${C_RESET} $*" >&2; }
log_error() { printf '%s\n' "${C_RED}[FAIL]${C_RESET} $*" >&2; }
log_diag()  { printf '%s\n' "       $*" >&2; }

die() {
    # die <exit-code> <message...>
    local code="$1"; shift
    log_error "$*"
    exit "$code"
}

# ---- command availability ---------------------------------------------------
have_cmd() { command -v "$1" >/dev/null 2>&1; }

require_cmd() {
    # require_cmd <cmd> [cmd...] - abort if any is missing.
    local missing=0 c
    for c in "$@"; do
        if ! have_cmd "$c"; then
            log_error "required command not found: $c"
            missing=1
        fi
    done
    [ "$missing" -eq 0 ] || die "$EXIT_FAIL" "install the missing dependencies and retry"
}

# ---- async polling ----------------------------------------------------------
wait_until() {
    # wait_until <description> <retries> <wait-seconds> -- <command...>
    # Returns 0 as soon as <command> succeeds; 1 if it never does in budget.
    local desc="$1" retries="$2" wait_s="$3"; shift 3
    [ "$1" = "--" ] && shift
    local i=1
    while [ "$i" -le "$retries" ]; do
        if "$@"; then
            return 0
        fi
        log_info "waiting for ${desc} (attempt ${i}/${retries})..."
        sleep "$wait_s"
        i=$((i + 1))
    done
    return 1
}

# ---- HTTP -------------------------------------------------------------------
# http_request <url> [extra curl args...]
# Sets:
#   HTTP_CODE - HTTP status ("000" when the connection/TLS handshake failed)
#   HTTP_BODY - response body
#   HTTP_ERR  - curl stderr (TLS/connection error detail)
# Returns curl's exit status: 0 = transport OK (inspect HTTP_CODE for 2xx/4xx),
# non-zero = transport/TLS failure. We deliberately do NOT pass --fail so we can
# tell a 403 (ACL) apart from a refused connection.
HTTP_CODE=""; HTTP_BODY=""; HTTP_ERR=""
# shellcheck disable=SC2034  # HTTP_CODE/HTTP_BODY/HTTP_ERR are read by sourcing scripts
http_request() {
    local url="$1"; shift
    local body_file err_file code rc
    body_file="$(mktemp)"; err_file="$(mktemp)"
    if code="$(curl -sS -o "$body_file" -w '%{http_code}' \
        --connect-timeout "${CURL_TIMEOUT:-5}" \
        --max-time "$(( ${CURL_TIMEOUT:-5} * 4 ))" \
        "$@" -- "$url" 2>"$err_file")"; then
        rc=0
    else
        rc=$?
    fi
    HTTP_CODE="$code"
    HTTP_BODY="$(cat "$body_file")"
    HTTP_ERR="$(cat "$err_file")"
    rm -f "$body_file" "$err_file"
    return "$rc"
}

tcp_reachable() {
    # tcp_reachable <host> <port> [timeout-seconds]
    # TCP-open ONLY. NEVER treat this as health: an open port can speak a
    # different protocol (e.g. TLS sitting on the plain HTTP port). Diagnostics use.
    local host="$1" port="$2" t="${3:-3}"
    if have_cmd timeout; then
        timeout "$t" bash -c ">/dev/tcp/${host}/${port}" 2>/dev/null
    else
        bash -c ">/dev/tcp/${host}/${port}" 2>/dev/null
    fi
}

# ---- JSON / Consul member parsing ------------------------------------------
strip_json_string() {
    # Turn a JSON scalar string like `"10.0.0.1:8300"` into 10.0.0.1:8300
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"   # ltrim
    s="${s%"${s##*[![:space:]]}"}"   # rtrim
    s="${s%\"}"; s="${s#\"}"
    printf '%s' "$s"
}

parse_members() {
    # Print one "NAME<TAB>ADDR<TAB>STATUSINT" line per Consul member.
    # Tries jq, then python3. Returns non-zero if neither can parse.
    local body="$1"
    if have_cmd jq; then
        printf '%s' "$body" | jq -r '.[]? | [.Name, .Addr, (.Status|tostring)] | @tsv' 2>/dev/null && return 0
    fi
    if have_cmd python3; then
        printf '%s' "$body" | python3 -c '
import sys, json
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(2)
if not isinstance(data, list):
    sys.exit(2)
for m in data:
    print("%s\t%s\t%s" % (m.get("Name",""), m.get("Addr",""), m.get("Status","")))
' 2>/dev/null && return 0
    fi
    return 3
}

# Consul serf status int -> word.
member_status_word() {
    case "$1" in
        0) printf 'none' ;;  1) printf 'alive' ;; 2) printf 'leaving' ;;
        3) printf 'left' ;;  4) printf 'failed' ;; *) printf 'status%s' "$1" ;;
    esac
}

members_alive_count() {
    local body="$1" out
    if out="$(parse_members "$body")" && [ -n "$out" ]; then
        printf '%s\n' "$out" | awk -F'\t' '$3==1{c++} END{print c+0}'
    else
        # Degraded: count "Status":1 occurrences directly.
        printf '%s' "$body" | grep -o '"Status"[[:space:]]*:[[:space:]]*1' | wc -l | tr -d '[:space:]'
    fi
}

members_total_count() {
    local body="$1" out
    if out="$(parse_members "$body")" && [ -n "$out" ]; then
        printf '%s\n' "$out" | grep -c .
    else
        printf '%s' "$body" | grep -o '"Name"[[:space:]]*:' | wc -l | tr -d '[:space:]'
    fi
}

members_problem_list() {
    # Space-separated "name(statusword)" for every member NOT alive.
    local body="$1" out
    out="$(parse_members "$body")" || return 0
    printf '%s\n' "$out" | awk -F'\t' '
        function word(s){ if(s==0)return "none"; if(s==1)return "alive";
            if(s==2)return "leaving"; if(s==3)return "left";
            if(s==4)return "failed"; return "status"s }
        $3!=1 && $1!="" { printf "%s(%s) ", $1, word($3) }'
}

# ---- Vault / Nomad JSON helpers (jq -> python3 -> grep) ---------------------
vault_sealed_state() {
    # Echo true|false|unknown from a Vault /v1/sys/seal-status body.
    local body="$1"
    if have_cmd jq; then
        local v; v="$(printf '%s' "$body" | jq -r '(.sealed|tostring) // "unknown"' 2>/dev/null)"
        case "$v" in true|false) printf '%s' "$v"; return 0 ;; esac
    fi
    case "$body" in
        *'"sealed":true'*|*'"sealed": true'*)   printf 'true' ; return 0 ;;
        *'"sealed":false'*|*'"sealed": false'*) printf 'false'; return 0 ;;
    esac
    printf 'unknown'
}

nomad_ready_count() {
    # Count nodes whose Status == "ready" in a Nomad /v1/nodes body.
    local body="$1"
    if have_cmd jq; then
        local n; n="$(printf '%s' "$body" | jq '[.[]? | select(.Status=="ready")] | length' 2>/dev/null)"
        case "$n" in ''|*[!0-9]*) ;; *) printf '%s' "$n"; return 0 ;; esac
    fi
    if have_cmd python3; then
        printf '%s' "$body" | python3 -c '
import sys, json
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(2)
print(sum(1 for x in d if isinstance(x, dict) and x.get("Status")=="ready") if isinstance(d, list) else 0)
' 2>/dev/null && return 0
    fi
    printf '%s' "$body" | grep -o '"Status"[[:space:]]*:[[:space:]]*"ready"' | wc -l | tr -d '[:space:]'
}

# ---- diagnostics block ------------------------------------------------------
diag_open() {
    printf '%s\n' "${C_YELLOW}---------------------------------------------------------------${C_RESET}" >&2
    printf '%s\n' "${C_YELLOW}${C_BOLD} DIAGNOSTICS: $*${C_RESET}" >&2
}
diag_kv()   { printf '   %-22s %s\n' "$1:" "$2" >&2; }
diag_line() { printf '   %s\n' "$*" >&2; }
diag_close() {
    printf '%s\n' "${C_YELLOW}---------------------------------------------------------------${C_RESET}" >&2
}

# ---- results + classified exit ---------------------------------------------
_code_priority() {
    # Higher = more specific / more likely the true root cause.
    case "$1" in
        "$EXIT_UNREACHABLE")    printf 70 ;;
        "$EXIT_DIRTY_STATE")    printf 60 ;;
        "$EXIT_TLS_MISCONFIG")  printf 55 ;;
        "$EXIT_PARTIAL_JOIN")   printf 50 ;;
        "$EXIT_ACL")            printf 45 ;;
        "$EXIT_STILL_STARTING") printf 40 ;;
        "$EXIT_FAIL")           printf 10 ;;
        *)                      printf 0  ;;
    esac
}

set_final_code() {
    # Upgrade FINAL_CODE only towards a higher-priority (more specific) code.
    local new="$1" curp newp
    curp="$(_code_priority "$FINAL_CODE")"
    newp="$(_code_priority "$new")"
    [ "$newp" -gt "$curp" ] && FINAL_CODE="$new"
    return 0
}

classify_name() {
    case "$1" in
        "$EXIT_OK")             printf 'OK' ;;
        "$EXIT_PARTIAL_JOIN")   printf 'PARTIAL_JOIN' ;;
        "$EXIT_STILL_STARTING") printf 'STILL_STARTING' ;;
        "$EXIT_DIRTY_STATE")    printf 'DIRTY_STATE' ;;
        "$EXIT_TLS_MISCONFIG")  printf 'TLS_MISCONFIG' ;;
        "$EXIT_UNREACHABLE")    printf 'UNREACHABLE' ;;
        "$EXIT_ACL")            printf 'ACL_NOT_BOOTSTRAPPED' ;;
        *)                      printf 'FAIL' ;;
    esac
}

record_result() {
    # record_result <name> <PASS|FAIL|WARN> <detail> [exit-code-on-fail]
    local name="$1" state="$2" detail="$3" code="${4:-$EXIT_FAIL}"
    RESULT_NAMES+=("$name")
    RESULT_STATES+=("$state")
    RESULT_DETAILS+=("$detail")
    case "$state" in
        PASS) PASS_COUNT=$((PASS_COUNT + 1)); log_ok "${name}: ${detail}" ;;
        WARN) WARN_COUNT=$((WARN_COUNT + 1)); log_warn "${name}: ${detail}" ;;
        FAIL) FAIL_COUNT=$((FAIL_COUNT + 1)); log_error "${name}: ${detail}"
              set_final_code "$code" ;;
        *)    log_info "${name}: ${detail}" ;;
    esac
}

print_summary() {
    local i n
    n="${#RESULT_NAMES[@]}"
    printf '\n%s\n' "${C_BOLD}===== SUMMARY =====${C_RESET}" >&2
    for (( i = 0; i < n; i++ )); do
        local state="${RESULT_STATES[$i]}" colour="$C_RESET"
        case "$state" in
            PASS) colour="$C_GREEN" ;; WARN) colour="$C_YELLOW" ;; FAIL) colour="$C_RED" ;;
        esac
        printf '  %s%-4s%s  %-28s %s\n' \
            "$colour" "$state" "$C_RESET" "${RESULT_NAMES[$i]}" "${RESULT_DETAILS[$i]}" >&2
    done
    printf '  %s\n' "-------------------" >&2
    printf '  %d passed, %d warning(s), %d failed\n' \
        "$PASS_COUNT" "$WARN_COUNT" "$FAIL_COUNT" >&2
}

finish() {
    # Print summary + the classified verdict, then exit FINAL_CODE.
    print_summary
    local label; label="$(classify_name "$FINAL_CODE")"
    if [ "$FINAL_CODE" -eq "$EXIT_OK" ]; then
        printf '%s\n' "${C_GREEN}${C_BOLD}VERDICT: ${label} (exit ${FINAL_CODE})${C_RESET}" >&2
    else
        printf '%s\n' "${C_RED}${C_BOLD}VERDICT: ${label} (exit ${FINAL_CODE})${C_RESET}" >&2
    fi
    exit "$FINAL_CODE"
}
