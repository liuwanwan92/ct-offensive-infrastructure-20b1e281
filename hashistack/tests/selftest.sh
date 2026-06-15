#!/usr/bin/env bash
# =============================================================================
# selftest.sh - pure-logic regression tests for the lib/ parsers & classifiers.
#
# Feeds canned API responses (fixtures/) into the library functions and asserts
# every classification: leader parse, member counting, partial/failed detection,
# the mode-aware endpoint resolution that prevents the TLS false-positive,
# Vault seal parsing, Nomad ready counting, and the exit-code priority logic.
#
# Requires NO cluster, NO docker, NO network -> safe to run in CI. Exercises the
# jq / python3 / grep fallbacks that happen to be present on the runner.
# =============================================================================
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
. "${SCRIPT_DIR}/lib/common.sh"
# shellcheck source=lib/consul.sh
. "${SCRIPT_DIR}/lib/consul.sh"

FIX="${SCRIPT_DIR}/fixtures"
PASS=0
FAILN=0

ok()  { PASS=$((PASS + 1)); printf '  %sok%s    %s\n'   "${C_GREEN}" "${C_RESET}" "$1"; }
bad() { FAILN=$((FAILN + 1)); printf '  %sFAIL%s  %s\n          expected[%s] got[%s]\n' "${C_RED}" "${C_RESET}" "$1" "$2" "$3"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "$2" "$3"; fi; }
has() { case "$3" in *"$2"*) ok "$1" ;; *) bad "$1" "contains:$2" "$3" ;; esac; }
rf()  { cat "${FIX}/$1"; }

log_step "selftest: JSON scalar parsing"
eq "strip_json_string unwraps quotes+colon" "10.10.100.11:8300" "$(strip_json_string '"10.10.100.11:8300"')"
eq "strip_json_string trims whitespace"     "x"                 "$(strip_json_string '  "x"  ')"
eq "strip_json_string empty string"         ""                  "$(strip_json_string '""')"

log_step "selftest: member status word mapping"
eq "status 1 -> alive"   "alive"   "$(member_status_word 1)"
eq "status 3 -> left"    "left"    "$(member_status_word 3)"
eq "status 4 -> failed"  "failed"  "$(member_status_word 4)"

log_step "selftest: member counting (alive / partial / empty)"
eq "alive fixture: 2 alive"   "2" "$(members_alive_count "$(rf members-alive.json)")"
eq "alive fixture: 2 total"   "2" "$(members_total_count "$(rf members-alive.json)")"
eq "partial fixture: 1 alive" "1" "$(members_alive_count "$(rf members-partial.json)")"
eq "partial fixture: 2 total" "2" "$(members_total_count "$(rf members-partial.json)")"
eq "empty fixture: 0 alive"   "0" "$(members_alive_count "$(rf members-empty.json)")"

# members_problem_list needs a working structured parser (jq/python3); probe the
# real capability via parse_members rather than mere command presence (the
# Windows Store python3 shim is on PATH but does not execute).
if [ -n "$(parse_members "$(rf members-alive.json)")" ]; then
    has "partial fixture names the failed member" "TESTING-NODE2(failed)" \
        "$(members_problem_list "$(rf members-partial.json)")"
else
    log_info "(skipping problem-list assertion: no working jq/python3 parser on this runner)"
fi

log_step "selftest: leader readiness format guard (must be ip:port)"
lv="$(strip_json_string "$(rf status-leader.json)")"
case "$lv" in *:*) ok "leader fixture parses as ip:port (${lv})" ;; *) bad "leader fixture ip:port" "*:*" "$lv" ;; esac
ev="$(strip_json_string '""')"
case "$ev" in *:*) bad "empty leader rejected" "no-colon" "$ev" ;; *) ok "empty leader correctly has no ip:port" ;; esac

log_step "selftest: mode-aware endpoint resolution (the false-positive fix)"
consul_resolve_mode plain "" ""
eq "plain: scheme http"          "http"  "$CONSUL_SCHEME"
eq "plain: api port 8500"        "8500"  "$CONSUL_API_PORT"
eq "plain: verify_incoming off"  "false" "$CONSUL_VERIFY_INCOMING"
eq "plain: no client TLS args"   "0"     "${#CONSUL_CURL_TLS_ARGS[@]}"

consul_resolve_mode tls "${FIX}/consul-tls-local.json" "/tmp/certs"
eq "tls: http port 8501"         "8501"  "$CONSUL_HTTP_PORT"
eq "tls: https port 8500"        "8500"  "$CONSUL_HTTPS_PORT"
eq "tls: api port is https 8500" "8500"  "$CONSUL_API_PORT"
eq "tls: scheme https"           "https" "$CONSUL_SCHEME"
eq "tls: verify_incoming on"     "true"  "$CONSUL_VERIFY_INCOMING"
eq "tls: client TLS args built"  "6"     "${#CONSUL_CURL_TLS_ARGS[@]}"

log_step "selftest: config-file scalar/bool parsing"
eq "cfg http port from tls local.json"      "8501" "$(_consul_cfg_num "${FIX}/consul-tls-local.json" http)"
eq "cfg verify_incoming from tls local.json" "true" "$(_consul_cfg_bool "${FIX}/consul-tls-local.json" verify_incoming)"

log_step "selftest: Vault seal-status parsing"
eq "sealed fixture -> true"    "true"  "$(vault_sealed_state "$(rf seal-status-sealed.json)")"
eq "unsealed fixture -> false" "false" "$(vault_sealed_state "$(rf seal-status-unsealed.json)")"

log_step "selftest: Nomad node ready counting"
eq "ready fixture -> 2 ready"   "2" "$(nomad_ready_count "$(rf nomad-nodes-ready.json)")"
eq "partial fixture -> 1 ready" "1" "$(nomad_ready_count "$(rf nomad-nodes-partial.json)")"

log_step "selftest: classified exit-code priority (most-specific wins)"
FINAL_CODE="$EXIT_OK"
set_final_code "$EXIT_FAIL"
eq "FAIL upgrades from OK"                "$EXIT_FAIL"        "$FINAL_CODE"
set_final_code "$EXIT_UNREACHABLE"
eq "UNREACHABLE outranks FAIL"            "$EXIT_UNREACHABLE" "$FINAL_CODE"
set_final_code "$EXIT_ACL"
eq "lower-priority ACL does not downgrade" "$EXIT_UNREACHABLE" "$FINAL_CODE"
eq "classify UNREACHABLE label"            "UNREACHABLE"       "$(classify_name "$EXIT_UNREACHABLE")"
eq "classify PARTIAL_JOIN label"           "PARTIAL_JOIN"      "$(classify_name "$EXIT_PARTIAL_JOIN")"
eq "classify TLS_MISCONFIG label"          "TLS_MISCONFIG"     "$(classify_name "$EXIT_TLS_MISCONFIG")"

printf '\n%s===== SELFTEST =====%s\n' "${C_BOLD}" "${C_RESET}"
printf '  %d passed, %d failed\n' "$PASS" "$FAILN"
if [ "$FAILN" -eq 0 ]; then
    printf '%sALL PASS%s\n' "${C_GREEN}${C_BOLD}" "${C_RESET}"
    exit 0
fi
printf '%sFAILURES: %d%s\n' "${C_RED}${C_BOLD}" "$FAILN" "${C_RESET}"
exit 1
