#!/usr/bin/env bash
# ==============================================================================
# dns-doctor.sh - Comprehensive DNS Resolution, Split-DNS & Resolver Doctor
# ==============================================================================
# Diagnoses local resolver configuration (/etc/hosts, /etc/resolv.conf,
# nsswitch.conf, systemd-resolved/scutil), tests general vs domain-specific
# resolution, queries A/AAAA/CNAME/MX/TXT/NS/PTR records, and compares system
# DNS against public resolvers (1.1.1.1, 8.8.8.8, 9.9.9.9).
#
# Usage:
#   ./dns-doctor.sh [OPTIONS] [domain]
#
# Options:
#   -d, --domain <domain>    Target domain/hostname to diagnose
#   -r, --records <list>     Record types to query (default: A,AAAA,CNAME,MX,NS)
#   -s, --servers <list>     DNS servers to compare (default: 1.1.1.1,8.8.8.8,9.9.9.9)
#       --non-interactive    Skip interactive prompts
#       --json               Emit JSON report
#       --no-color           Disable colored terminal output
#   -h, --help               Show this help message
# ==============================================================================

set -uo pipefail

SCRIPT_VERSION="1.0.0"
OS_TYPE="$(uname -s)"
TARGET_DOMAIN=""
RECORD_TYPES="A,AAAA,CNAME,MX,NS"
PUBLIC_SERVERS="1.1.1.1,8.8.8.8,9.9.9.9"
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
DNS Doctor v${SCRIPT_VERSION} - DNS Configuration, Record & Resolver Diagnostics

Usage:
  $(basename "$0") [OPTIONS] [domain]

Options:
  -d, --domain <domain>    Target domain/hostname to diagnose
  -r, --records <list>     Record types (default: A,AAAA,CNAME,MX,NS)
  -s, --servers <list>     Public DNS servers to compare (default: 1.1.1.1,8.8.8.8,9.9.9.9)
      --non-interactive    Skip interactive prompts
      --json               Emit JSON report
      --no-color           Disable ANSI colors
  -h, --help               Show this help message
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -d|--domain)  TARGET_DOMAIN="${2:-}"; shift 2 ;;
            -r|--records) RECORD_TYPES="${2:-A,AAAA,CNAME,MX,NS}"; shift 2 ;;
            -s|--servers) PUBLIC_SERVERS="${2:-1.1.1.1,8.8.8.8,9.9.9.9}"; shift 2 ;;
            --non-interactive) NON_INTERACTIVE=true; shift ;;
            --json)       OUTPUT_JSON=true; shift ;;
            --no-color)   USE_COLOR=false; shift ;;
            -h|--help)    show_help; exit 0 ;;
            -*) echo "Unknown option: $1" >&2; exit 1 ;;
            *)  TARGET_DOMAIN="$1"; shift ;;
        esac
    done
}

check_system_dns_config() {
    section "1. Local DNS Configuration"

    if [[ -f /etc/resolv.conf ]]; then
        local ns_list search_list
        ns_list="$(awk '/^nameserver /{printf $2" "}' /etc/resolv.conf 2>/dev/null || true)"
        search_list="$(awk '/^(search|domain) /{for(i=2;i<=NF;i++) printf $i" "}' /etc/resolv.conf 2>/dev/null || true)"
        if [[ -z "$ns_list" ]]; then
            log_fail "No nameserver entries found in /etc/resolv.conf."
            add_cause "Empty or missing nameservers in /etc/resolv.conf."
            add_fix "Add a valid nameserver (e.g. 'nameserver 1.1.1.1') or restart systemd-resolved/NetworkManager."
        else
            log_pass "Nameserver(s) in /etc/resolv.conf: ${ns_list}"
        fi
        [[ -n "$search_list" ]] && log_info "Search domain(s): ${search_list}"
    else
        log_warn "/etc/resolv.conf not found."
    fi

    if [[ -f /etc/nsswitch.conf ]]; then
        local hosts_line
        hosts_line="$(awk '/^hosts:/{print $0; exit}' /etc/nsswitch.conf 2>/dev/null || true)"
        [[ -n "$hosts_line" ]] && log_info "nsswitch hosts order: ${hosts_line}"
    fi

    if [[ "$OS_TYPE" == "Darwin" ]] && command_exists scutil; then
        local dns_cnt
        dns_cnt="$(scutil --dns 2>/dev/null | grep -c 'nameserver\[' || true)"
        log_info "macOS scutil reports ${dns_cnt} active resolver entry/entries."
    elif command_exists resolvectl; then
        if resolvectl status >/dev/null 2>&1; then
            log_pass "systemd-resolved is active."
        else
            log_info "systemd-resolved is not active."
        fi
    fi
}

check_hosts_file() {
    section "2. /etc/hosts Override Check"
    if [[ ! -f /etc/hosts ]]; then
        log_warn "/etc/hosts does not exist."
        return 0
    fi
    if [[ -n "$TARGET_DOMAIN" ]]; then
        local match
        match="$(grep -iE "(^|[[:space:]])${TARGET_DOMAIN//./\\.}([[:space:]]|$)" /etc/hosts 2>/dev/null || true)"
        if [[ -n "$match" ]]; then
            log_warn "Found static override for '${TARGET_DOMAIN}' in /etc/hosts: ${match}"
            add_fix "If IP changed, update or remove the entry in /etc/hosts."
        else
            log_pass "No static /etc/hosts override for '${TARGET_DOMAIN}'."
        fi
    else
        local custom_count
        custom_count="$(grep -cvE '^(#|[[:space:]]*$|127\.|::1|fe00::|ff00::|ff02::)' /etc/hosts 2>/dev/null || true)"
        log_info "/etc/hosts contains ${custom_count} custom non-loopback host mapping(s)."
    fi
}

resolve_with_system() {
    local host="$1"
    if command_exists getent; then
        getent ahosts "$host" 2>/dev/null | awk '{print $1}' | uniq | tr '\n' ' '
    elif command_exists python3; then
        python3 -c "import socket,sys; print(socket.gethostbyname(sys.argv[1]))" "$host" 2>/dev/null || true
    fi
}

check_general_dns() {
    section "3. Baseline System DNS Health"
    local sample="github.com"
    local ans
    ans="$(resolve_with_system "$sample")"
    if [[ -n "$ans" ]]; then
        log_pass "Baseline DNS resolution works (${sample} -> ${ans})."
        return 0
    else
        log_fail "Baseline DNS failed for '${sample}'."
        add_cause "System DNS resolver cannot resolve public domains."
        add_fix "Check network connectivity, VPN split-DNS, or test public DNS directly (e.g. 'dig @1.1.1.1 github.com')."
        return 1
    fi
}

check_target_domain() {
    [[ -z "$TARGET_DOMAIN" ]] && return 0
    section "4. Target Domain Diagnosis: ${TARGET_DOMAIN}"

    local sys_ans
    sys_ans="$(resolve_with_system "$TARGET_DOMAIN")"
    if [[ -n "$sys_ans" ]]; then
        log_pass "System resolver resolved '${TARGET_DOMAIN}' -> ${sys_ans}"
    else
        log_fail "System resolver could NOT resolve '${TARGET_DOMAIN}'."
        add_cause "System DNS failed to resolve '${TARGET_DOMAIN}'."
    fi

    # Query requested record types
    if command_exists dig; then
        local rtype
        IFS=',' read -ra rtypes <<< "$RECORD_TYPES"
        for rtype in "${rtypes[@]}"; do
            local out
            out="$(dig +short +time=2 +tries=1 "$TARGET_DOMAIN" "$rtype" 2>/dev/null | tr '\n' ' ' || true)"
            if [[ -n "$out" ]]; then
                log_info "Record ${rtype}: ${out}"
            else
                log_info "Record ${rtype}: <none>"
            fi
        done

        # Compare against public DNS servers
        section "5. Resolver Comparison (${TARGET_DOMAIN})"
        local srv
        IFS=',' read -ra servers <<< "$PUBLIC_SERVERS"
        for srv in "${servers[@]}"; do
            local pub_out query_ms
            pub_out="$(dig +time=2 +tries=1 @"$srv" "$TARGET_DOMAIN" A 2>/dev/null || true)"
            local ans_ips status_txt
            ans_ips="$(printf "%s\n" "$pub_out" | awk '/^[^;]/ && $4=="A"{printf $5" "}' || true)"
            status_txt="$(printf "%s\n" "$pub_out" | awk -F'status: ' '/status:/{split($2,a,","); print a[1]; exit}' || true)"
            query_ms="$(printf "%s\n" "$pub_out" | awk '/Query time:/{print $4" "$5; exit}' || true)"

            if [[ -n "$ans_ips" ]]; then
                log_pass "@${srv} (${query_ms:-?}): ${ans_ips}"
                if [[ -z "$sys_ans" ]]; then
                    add_cause "Local DNS failed for '${TARGET_DOMAIN}', while @${srv} returned ${ans_ips}."
                    add_fix "Flush local DNS cache or switch resolver to ${srv}."
                fi
            else
                log_warn "@${srv} (${status_txt:-timeout}): no A record returned."
                if [[ "$status_txt" == "NXDOMAIN" ]]; then
                    add_cause "Domain '${TARGET_DOMAIN}' returned NXDOMAIN on @${srv} (typo, non-existent domain, or internal-only host)."
                    add_fix "Check spelling of '${TARGET_DOMAIN}' or connect VPN if it is a private internal domain."
                fi
            fi
        done
    else
        log_warn "'dig' not installed; skipping record-type & multi-resolver comparison."
        add_fix "Install dnsutils/bind-utils for full dig diagnostics."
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
        printf "{\n  \"doctor\": \"dns\",\n  \"version\": \"%s\",\n  \"domain\": \"%s\",\n  \"score\": %d,\n  \"status\": \"%s\",\n  \"counts\": {\"pass\": %d, \"warn\": %d, \"fail\": %d},\n  \"root_causes\": [" \
            "$SCRIPT_VERSION" "$(json_escape "$TARGET_DOMAIN")" "$score" "$status" "$PASS_COUNT" "$WARN_COUNT" "$FAIL_COUNT"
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

    section "DNS Health Summary"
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
    if [[ -z "$TARGET_DOMAIN" && "$NON_INTERACTIVE" == false && "$OUTPUT_JSON" == false ]]; then
        read -r -p "Domain to diagnose (press Enter for baseline system DNS only): " TARGET_DOMAIN
    fi
    if [[ "$OUTPUT_JSON" == false ]]; then
        echo "${C_CYAN}${C_BOLD}DNS Doctor v${SCRIPT_VERSION}${C_RESET}"
    fi
    check_system_dns_config
    check_hosts_file
    check_general_dns || true
    check_target_domain
    render_report
}

main "$@"
