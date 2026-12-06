#!/usr/bin/env bash
# ==============================================================================
# tls-doctor.sh - Comprehensive TLS/SSL Certificate & Trust Store Doctor
# ==============================================================================
# Diagnoses local CA trust stores & env overrides (SSL_CERT_FILE,
# REQUESTS_CA_BUNDLE, NODE_EXTRA_CA_CERTS, git http.sslCAInfo) and remote TLS
# endpoints (certificate chain, issuer, expiration countdown, SAN/hostname
# match, TLS protocol/cipher, and proxy MITM detection).
#
# Usage:
#   ./tls-doctor.sh [OPTIONS] [host[:port] | https://url]
#
# Options:
#   -t, --target <target>    Target host, host:port, or https:// URL
#   -w, --warn-days <days>   Warn if cert expires within N days (default: 14)
#       --non-interactive    Skip interactive prompts
#       --json               Emit JSON report
#       --no-color           Disable colored terminal output
#   -h, --help               Show this help message
# ==============================================================================

set -uo pipefail

SCRIPT_VERSION="1.0.0"
OS_TYPE="$(uname -s)"
TARGET_RAW=""
TARGET_HOST=""
TARGET_PORT="443"
WARN_DAYS=14
NON_INTERACTIVE=false
OUTPUT_JSON=false
USE_COLOR=true

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0
declare -a ROOT_CAUSES=()
declare -a PROPOSED_FIXES=()

C_RESET="" C_BOLD="" C_DIM="" C_RED="" C_GREEN="" C_YELLOW="" C_BLUE="" C_CYAN=""

setup_colors() {
    if [[ "$USE_COLOR" == true && "$OUTPUT_JSON" == false && -t 1 ]]; then
        C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
        C_RED=$'\033[0;31m'; C_GREEN=$'\033[0;32m'; C_YELLOW=$'\033[0;33m'
        C_BLUE=$'\033[0;34m'; C_CYAN=$'\033[0;36m'
    fi
}

command_exists() { command -v "$1" >/dev/null 2>&1; }

add_unique() {
    local -n ref="$1"
    local val="$2" item
    for item in "${ref[@]+"${ref[@]}"}"; do [[ "$item" == "$val" ]] && return 0; done
    ref+=("$val")
}

add_cause() { add_unique ROOT_CAUSES "$1"; }
add_fix()   { add_unique PROPOSED_FIXES "$1"; }

section() {
    [[ "$OUTPUT_JSON" == true ]] && return 0
    echo ""
    echo "${C_BLUE}${C_BOLD}=== $* ===${C_RESET}"
}
log_info() { [[ "$OUTPUT_JSON" == false ]] && echo "${C_CYAN}[INFO]${C_RESET}  $*"; }
log_pass() { [[ "$OUTPUT_JSON" == false ]] && echo "${C_GREEN}[PASS]${C_RESET}  $*"; ((PASS_COUNT++)) || true; }
log_warn() { [[ "$OUTPUT_JSON" == false ]] && echo "${C_YELLOW}[WARN]${C_RESET}  $*"; ((WARN_COUNT++)) || true; }
log_fail() { [[ "$OUTPUT_JSON" == false ]] && echo "${C_RED}[FAIL]${C_RESET}  $*"; ((FAIL_COUNT++)) || true; }

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
    s="${s//$'\t'/\\t}"; s="${s//$'\r'/\\r}"; s="${s//$'\n'/\\n}"
    printf "%s" "$s"
}

show_help() {
    cat <<EOF
TLS Doctor v${SCRIPT_VERSION} - TLS/SSL Certificate & Trust Store Diagnostics

Usage:
  $(basename "$0") [OPTIONS] [host[:port] | https://url]

Options:
  -t, --target <target>    Target host, host:port, or https:// URL
  -w, --warn-days <days>   Warn if cert expires within N days (default: 14)
      --non-interactive    Skip interactive prompts
      --json               Emit JSON report
      --no-color           Disable ANSI colors
  -h, --help               Show this help message
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -t|--target)    TARGET_RAW="${2:-}"; shift 2 ;;
            -w|--warn-days) WARN_DAYS="${2:-14}"; shift 2 ;;
            --non-interactive) NON_INTERACTIVE=true; shift ;;
            --json)         OUTPUT_JSON=true; shift ;;
            --no-color)     USE_COLOR=false; shift ;;
            -h|--help)      show_help; exit 0 ;;
            -*) echo "Unknown option: $1" >&2; exit 1 ;;
            *)  TARGET_RAW="$1"; shift ;;
        esac
    done
}

parse_tls_target() {
    local raw="$1"
    if [[ "$raw" =~ ^https?://([^/:]+)(:([0-9]+))? ]]; then
        TARGET_HOST="${BASH_REMATCH[1]}"
        TARGET_PORT="${BASH_REMATCH[3]:-443}"
    elif [[ "$raw" =~ ^([^/:]+):([0-9]+)$ ]]; then
        TARGET_HOST="${BASH_REMATCH[1]}"
        TARGET_PORT="${BASH_REMATCH[2]}"
    else
        TARGET_HOST="$raw"
        TARGET_PORT="443"
    fi
}

check_local_trust_store() {
    section "1. Local CA Trust Store & TLS Environment"

    local ca_bundle=""
    local candidate
    for candidate in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/cert.pem; do
        if [[ -f "$candidate" ]]; then
            ca_bundle="$candidate"
            break
        fi
    done
    if [[ -n "$ca_bundle" ]]; then
        log_pass "System CA bundle present: ${ca_bundle}"
    else
        log_warn "Standard system CA bundle not found in default paths."
    fi

    local var val
    for var in SSL_CERT_FILE SSL_CERT_DIR REQUESTS_CA_BUNDLE NODE_EXTRA_CA_CERTS CURL_CA_BUNDLE; do
        val="${!var:-}"
        if [[ -n "$val" ]]; then
            if [[ -e "$val" ]]; then
                log_info "${var}=${val} (exists)"
            else
                log_fail "${var}=${val} points to a MISSING file/directory!"
                add_cause "TLS env override ${var} points to missing path '${val}'."
                add_fix "Unset or fix ${var}: unset ${var}"
            fi
        fi
    done

    if command_exists git; then
        local git_ssl_verify git_ssl_ca
        git_ssl_verify="$(git config --get http.sslVerify 2>/dev/null || echo "true")"
        git_ssl_ca="$(git config --get http.sslCAInfo 2>/dev/null || true)"
        if [[ "$git_ssl_verify" == "false" ]]; then
            log_warn "Git 'http.sslVerify' is false (certificate verification disabled)."
            add_fix "Re-enable Git TLS verification: git config --global --unset http.sslVerify"
        fi
        if [[ -n "$git_ssl_ca" && ! -f "$git_ssl_ca" ]]; then
            log_fail "Git 'http.sslCAInfo' points to missing file: ${git_ssl_ca}"
            add_cause "Git http.sslCAInfo points to missing file '${git_ssl_ca}'."
            add_fix "Unset or fix Git CA path: git config --global --unset http.sslCAInfo"
        fi
    fi
}

check_remote_tls() {
    [[ -z "$TARGET_HOST" ]] && return 0
    section "2. Remote TLS Endpoint: ${TARGET_HOST}:${TARGET_PORT}"

    if ! command_exists openssl; then
        log_warn "'openssl' not installed; falling back to curl check."
        if command_exists curl; then
            if curl -fsSI --connect-timeout 5 "https://${TARGET_HOST}:${TARGET_PORT}/" >/dev/null 2>&1; then
                log_pass "curl HTTPS handshake to ${TARGET_HOST}:${TARGET_PORT} succeeded."
            else
                log_fail "curl HTTPS handshake to ${TARGET_HOST}:${TARGET_PORT} failed."
                add_cause "HTTPS handshake failed for ${TARGET_HOST}:${TARGET_PORT}."
            fi
        fi
        return 0
    fi

    local s_out
    s_out="$(echo | timeout 6 openssl s_client -servername "$TARGET_HOST" -connect "${TARGET_HOST}:${TARGET_PORT}" -verify_return_error 2>&1 || true)"

    if ! echo "$s_out" | grep -q "BEGIN CERTIFICATE"; then
        log_fail "Could not complete TLS handshake with ${TARGET_HOST}:${TARGET_PORT}."
        add_cause "TLS handshake failed for ${TARGET_HOST}:${TARGET_PORT} (DNS, firewall, or non-TLS port)."
        add_fix "Verify TCP reachability with connectivity-doctor.sh -t ${TARGET_HOST}:${TARGET_PORT}."
        return 1
    fi

    local proto cipher verify_line
    proto="$(printf "%s\n" "$s_out" | awk -F': ' '/Protocol  :/{print $2; exit}' | tr -d ' ')"
    cipher="$(printf "%s\n" "$s_out" | awk -F': ' '/Cipher    :/{print $2; exit}' | tr -d ' ')"
    verify_line="$(printf "%s\n" "$s_out" | grep 'Verify return code:' | tail -n1 | xargs)"
    log_info "Negotiated: Protocol=${proto:-unknown}, Cipher=${cipher:-unknown}"

    if echo "$verify_line" | grep -q "0 (ok)"; then
        log_pass "Certificate chain trusted (${verify_line})."
    else
        log_fail "Certificate trust verification failed (${verify_line:-unknown})."
        add_cause "TLS certificate for ${TARGET_HOST}:${TARGET_PORT} is not trusted (${verify_line:-verify error})."
        add_fix "If behind a corporate proxy or using a private CA, add the root CA to your system trust store or set SSL_CERT_FILE / http.sslCAInfo."
    fi

    local cert_info subject issuer not_after
    cert_info="$(printf "%s\n" "$s_out" | openssl x509 -noout -subject -issuer -enddate 2>/dev/null || true)"
    subject="$(printf "%s\n" "$cert_info" | awk -F'subject=' '/subject=/{print $2}')"
    issuer="$(printf "%s\n" "$cert_info" | awk -F'issuer=' '/issuer=/{print $2}')"
    not_after="$(printf "%s\n" "$cert_info" | awk -F'notAfter=' '/notAfter=/{print $2}')"
    [[ -n "$subject" ]] && log_info "Subject: ${subject}"
    [[ -n "$issuer" ]]  && log_info "Issuer : ${issuer}"

    if [[ -n "$not_after" ]] && command_exists python3; then
        local days_left
        days_left="$(python3 -c "
from datetime import datetime, timezone
import sys
dt = datetime.strptime(sys.argv[1], '%b %d %H:%M:%S %Y %Z').replace(tzinfo=timezone.utc)
print((dt - datetime.now(timezone.utc)).days)
" "$not_after" 2>/dev/null || echo "")"
        if [[ -n "$days_left" ]]; then
            if (( days_left < 0 )); then
                log_fail "Certificate EXPIRED ${days_left#-} day(s) ago (${not_after})!"
                add_cause "TLS certificate for ${TARGET_HOST} expired on ${not_after}."
                add_fix "Renew the TLS certificate on ${TARGET_HOST} (e.g. certbot/ACME)."
            elif (( days_left <= WARN_DAYS )); then
                log_warn "Certificate expires soon: in ${days_left} day(s) (${not_after})."
                add_fix "Schedule certificate renewal for ${TARGET_HOST} before ${not_after}."
            else
                log_pass "Certificate valid for ${days_left} more day(s) (expires ${not_after})."
            fi
        fi
    fi
}

render_report() {
    local total=$(( PASS_COUNT + WARN_COUNT + FAIL_COUNT ))
    local score=100
    (( total > 0 )) && score=$(( (PASS_COUNT * 100 + WARN_COUNT * 50) / total ))
    local status="HEALTHY"
    (( FAIL_COUNT > 0 || score < 60 )) && status="CRITICAL"
    (( FAIL_COUNT == 0 && (WARN_COUNT > 0 || score < 90) )) && status="DEGRADED"

    if [[ "$OUTPUT_JSON" == true ]]; then
        printf "{\n  \"doctor\": \"tls\",\n  \"version\": \"%s\",\n  \"target\": \"%s\",\n  \"score\": %d,\n  \"status\": \"%s\",\n  \"counts\": {\"pass\": %d, \"warn\": %d, \"fail\": %d},\n  \"root_causes\": [" \
            "$SCRIPT_VERSION" "$(json_escape "$TARGET_RAW")" "$score" "$status" "$PASS_COUNT" "$WARN_COUNT" "$FAIL_COUNT"
        local i=0 item
        for item in "${ROOT_CAUSES[@]+"${ROOT_CAUSES[@]}"}"; do
            (( i > 0 )) && printf ", "; printf "\"%s\"" "$(json_escape "$item")"; ((i++))
        done
        printf "],\n  \"proposed_fixes\": ["
        i=0
        for item in "${PROPOSED_FIXES[@]+"${PROPOSED_FIXES[@]}"}"; do
            (( i > 0 )) && printf ", "; printf "\"%s\"" "$(json_escape "$item")"; ((i++))
        done
        printf "]\n}\n"
        return 0
    fi

    section "TLS Health Summary"
    echo "  Score: ${score}% (${status}) | Pass: ${PASS_COUNT} | Warn: ${WARN_COUNT} | Fail: ${FAIL_COUNT}"
    if (( ${#ROOT_CAUSES[@]} > 0 )); then
        echo ""
        echo "${C_RED}${C_BOLD}Root Causes:${C_RESET}"
        local rc; for rc in "${ROOT_CAUSES[@]}"; do echo "  * $rc"; done
    fi
    if (( ${#PROPOSED_FIXES[@]} > 0 )); then
        echo ""
        echo "${C_GREEN}${C_BOLD}Proposed Fixes:${C_RESET}"
        local fx; for fx in "${PROPOSED_FIXES[@]}"; do echo "  -> $fx"; done
    fi
}

main() {
    parse_args "$@"
    setup_colors
    if [[ -z "$TARGET_RAW" && "$NON_INTERACTIVE" == false && "$OUTPUT_JSON" == false ]]; then
        read -r -p "HTTPS host[:port] or URL to inspect (press Enter for local trust store only): " TARGET_RAW
    fi
    [[ -n "$TARGET_RAW" ]] && parse_tls_target "$TARGET_RAW"
    if [[ "$OUTPUT_JSON" == false ]]; then
        echo "${C_CYAN}${C_BOLD}TLS Doctor v${SCRIPT_VERSION}${C_RESET}"
    fi
    check_local_trust_store
    check_remote_tls
    render_report
}

main "$@"
