#!/usr/bin/env bash
# ==============================================================================
# firewall-doctor.sh - Comprehensive Firewall, Port Policy & Fail2Ban Doctor
# ==============================================================================
# Diagnoses local firewall state across ufw, firewalld, nftables, iptables,
# macOS pfctl, Docker chains, and Fail2Ban IP bans, and correlates whether a
# specific port is listening vs. allowed/blocked locally or upstream.
#
# Usage:
#   ./firewall-doctor.sh [OPTIONS]
#
# Options:
#   -p, --port <port>        Check if TCP/UDP port is allowed & listening
#       --proto <tcp|udp>    Protocol for port check (default: tcp)
#   -t, --target <ip>        Optional client/remote IP to check in Fail2Ban/rules
#       --non-interactive    Skip interactive prompts
#       --json               Emit JSON report
#       --no-color           Disable colored terminal output
#   -h, --help               Show this help message
# ==============================================================================

set -uo pipefail

SCRIPT_VERSION="1.0.0"
OS_TYPE="$(uname -s)"
CHECK_PORT=""
CHECK_PROTO="tcp"
TARGET_IP=""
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
Firewall Doctor v${SCRIPT_VERSION} - OS Firewall, Port Policy & Fail2Ban Diagnostics

Usage:
  $(basename "$0") [OPTIONS]

Options:
  -p, --port <port>        Check if TCP/UDP port is allowed & listening
      --proto <tcp|udp>    Protocol for port check (default: tcp)
  -t, --target <ip>        Optional IP to check in Fail2Ban/firewall rules
      --non-interactive    Skip interactive prompts
      --json               Emit JSON report
      --no-color           Disable ANSI colors
  -h, --help               Show this help message
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -p|--port)   CHECK_PORT="${2:-}"; shift 2 ;;
            --proto)     CHECK_PROTO="${2:-tcp}"; shift 2 ;;
            -t|--target) TARGET_IP="${2:-}"; shift 2 ;;
            --non-interactive) NON_INTERACTIVE=true; shift ;;
            --json)      OUTPUT_JSON=true; shift ;;
            --no-color)  USE_COLOR=false; shift ;;
            -h|--help)   show_help; exit 0 ;;
            *) echo "Unknown option: $1" >&2; exit 1 ;;
        esac
    done
}

# Run a command with sudo -n if not root; return 126 if privileges insufficient.
run_priv() {
    if [[ "$(id -u)" -eq 0 ]]; then
        "$@" 2>/dev/null
        return $?
    elif command_exists sudo && sudo -n true 2>/dev/null; then
        sudo -n "$@" 2>/dev/null
        return $?
    fi
    return 126
}

check_privileges() {
    section "1. Privilege Context"
    if [[ "$(id -u)" -eq 0 ]]; then
        log_pass "Running as root (full firewall inspection available)."
    elif command_exists sudo && sudo -n true 2>/dev/null; then
        log_pass "Passwordless sudo available (full firewall inspection available)."
    else
        log_warn "Not running as root; some kernel firewall rules (iptables/nftables/pfctl) may require 'sudo'."
        add_fix "Run with 'sudo ./firewall-doctor.sh' for complete kernel rule inspection."
    fi
}

check_ufw_and_firewalld() {
    section "2. Firewall Frontends (UFW / firewalld / pfctl)"
    local any_frontend=false

    if command_exists ufw; then
        any_frontend=true
        local ufw_out="" ufw_rc=0
        ufw_out="$(run_priv ufw status verbose)" || ufw_rc=$?
        if [[ $ufw_rc -eq 126 ]]; then
            log_info "UFW installed (run with sudo to inspect status)."
        elif echo "$ufw_out" | grep -qi "Status: active"; then
            log_info "UFW is ACTIVE."
            local def_in
            def_in="$(printf "%s\n" "$ufw_out" | awk -F'Default: ' '/Default:/{print $2; exit}')"
            [[ -n "$def_in" ]] && log_info "UFW defaults: ${def_in}"
            if [[ -n "$CHECK_PORT" ]]; then
                if echo "$ufw_out" | grep -qE "(^|[[:space:]])${CHECK_PORT}(/${CHECK_PROTO})?[[:space:]].*ALLOW"; then
                    log_pass "UFW allows ${CHECK_PORT}/${CHECK_PROTO}."
                else
                    log_fail "UFW is active and ${CHECK_PORT}/${CHECK_PROTO} is NOT explicitly allowed!"
                    add_cause "UFW firewall is blocking inbound ${CHECK_PORT}/${CHECK_PROTO}."
                    add_fix "Allow port in UFW: sudo ufw allow ${CHECK_PORT}/${CHECK_PROTO}"
                fi
            fi
        else
            log_pass "UFW is inactive."
        fi
    fi

    if command_exists firewall-cmd; then
        any_frontend=true
        local fw_rc=0
        run_priv firewall-cmd --state >/dev/null || fw_rc=$?
        if [[ $fw_rc -eq 126 ]]; then
            log_info "firewalld installed (run with sudo to inspect status)."
        elif [[ $fw_rc -eq 0 ]]; then
            log_info "firewalld is ACTIVE."
            if [[ -n "$CHECK_PORT" ]]; then
                if run_priv firewall-cmd --list-ports | grep -qw "${CHECK_PORT}/${CHECK_PROTO}"; then
                    log_pass "firewalld allows ${CHECK_PORT}/${CHECK_PROTO}."
                else
                    log_fail "firewalld is active and ${CHECK_PORT}/${CHECK_PROTO} is NOT in --list-ports!"
                    add_cause "firewalld is blocking inbound ${CHECK_PORT}/${CHECK_PROTO}."
                    add_fix "Allow port in firewalld: sudo firewall-cmd --permanent --add-port=${CHECK_PORT}/${CHECK_PROTO} && sudo firewall-cmd --reload"
                fi
            fi
        else
            log_pass "firewalld is inactive."
        fi
    fi

    if [[ "$OS_TYPE" == "Darwin" ]] && command_exists pfctl; then
        any_frontend=true
        local pf_out="" pf_rc=0
        pf_out="$(run_priv pfctl -s info)" || pf_rc=$?
        if [[ $pf_rc -eq 126 ]]; then
            log_info "macOS pfctl available (run with sudo to inspect)."
        elif echo "$pf_out" | grep -qi "Status: Enabled"; then
            log_info "macOS PF firewall is ENABLED."
        else
            log_pass "macOS PF firewall is disabled."
        fi
    fi

    if [[ "$any_frontend" == false ]]; then
        log_info "No UFW / firewalld / pfctl frontend detected."
    fi
}

check_kernel_tables() {
    section "3. Kernel Packet Filters (iptables / nftables / Docker)"
    if command_exists iptables; then
        local ipt_out="" ipt_rc=0
        ipt_out="$(run_priv iptables -L INPUT -n)" || ipt_rc=$?
        if [[ $ipt_rc -eq 126 ]]; then
            log_info "iptables present (run with sudo to inspect INPUT chain)."
        elif [[ -n "$ipt_out" ]]; then
            local policy
            policy="$(printf "%s\n" "$ipt_out" | awk '/Chain INPUT/{gsub(/[()]/,"",$4); print $4; exit}')"
            local drop_rules
            drop_rules="$(printf "%s\n" "$ipt_out" | grep -cE '^(DROP|REJECT)' || true)"
            log_info "iptables INPUT policy=${policy:-unknown}, DROP/REJECT rules=${drop_rules}"
            if [[ "$policy" == "DROP" || "$policy" == "REJECT" || "$drop_rules" -gt 0 ]]; then
                if [[ -n "$CHECK_PORT" ]] && ! printf "%s\n" "$ipt_out" | grep -qE "dpt:${CHECK_PORT}([[:space:]]|$)"; then
                    log_warn "iptables INPUT has ${policy} policy or DROP/REJECT rules without an explicit rule for dpt:${CHECK_PORT}."
                    add_fix "Allow port in iptables: sudo iptables -I INPUT -p ${CHECK_PROTO} --dport ${CHECK_PORT} -j ACCEPT"
                else
                    log_pass "iptables INPUT checked."
                fi
            else
                log_pass "iptables INPUT policy is ACCEPT with no DROP/REJECT rules."
            fi
        fi
    fi

    if command_exists nft; then
        local nft_out="" nft_rc=0
        nft_out="$(run_priv nft list ruleset)" || nft_rc=$?
        if [[ $nft_rc -eq 126 ]]; then
            log_info "nftables present (run with sudo to inspect ruleset)."
        elif [[ -n "$nft_out" ]]; then
            local nft_drops
            nft_drops="$(printf "%s\n" "$nft_out" | grep -cE 'policy drop|drop|reject' || true)"
            log_info "nftables active (${nft_drops} drop/reject statement(s))."
        else
            log_pass "nftables ruleset is empty."
        fi
    fi
}

check_fail2ban() {
    section "4. Fail2Ban & IP Ban Status"
    if ! command_exists fail2ban-client; then
        log_info "Fail2Ban is not installed."
        return 0
    fi

    local jails="" f2b_rc=0
    jails="$(run_priv fail2ban-client status | awk -F: '/Jail list/{print $2}' | tr ',' ' ' | xargs)" || f2b_rc=$?
    if [[ $f2b_rc -eq 126 ]]; then
        log_info "Fail2Ban installed (run with sudo to inspect banned IPs)."
        return 0
    elif [[ -z "$jails" ]]; then
        log_pass "Fail2Ban is running with no active jails."
        return 0
    fi

    local jail banned
    for jail in $jails; do
        banned="$(run_priv fail2ban-client status "$jail" | awk -F: '/Banned IP list/{print $2}' | xargs)"
        if [[ -n "$banned" ]]; then
            log_warn "Fail2Ban jail '${jail}' has banned IP(s): ${banned}"
            if [[ -n "$TARGET_IP" ]] && [[ " $banned " == *" $TARGET_IP "* ]]; then
                log_fail "Target IP ${TARGET_IP} is BANNED in Fail2Ban jail '${jail}'!"
                add_cause "Fail2Ban jail '${jail}' banned IP ${TARGET_IP}."
                add_fix "Unban IP: sudo fail2ban-client set ${jail} unbanip ${TARGET_IP}"
            fi
        else
            log_pass "Fail2Ban jail '${jail}' has 0 banned IPs."
        fi
    done
}

check_port_listener_correlation() {
    [[ -z "$CHECK_PORT" ]] && return 0
    section "5. Port Listener Correlation (${CHECK_PORT}/${CHECK_PROTO})"

    if command_exists ss; then
        local ss_flag="-tlnp"
        [[ "$CHECK_PROTO" == "udp" ]] && ss_flag="-ulnp"
        local match
        match="$(ss "$ss_flag" 2>/dev/null | grep -E ":${CHECK_PORT}[[:space:]]" || true)"
        if [[ -n "$match" ]]; then
            log_pass "A process IS listening on ${CHECK_PORT}/${CHECK_PROTO}:"
            [[ "$OUTPUT_JSON" == false ]] && echo "$match" | sed 's/^/        /'
            if echo "$match" | grep -qE '127\.0\.0\.1:|::1:'; then
                log_warn "Service is bound to localhost (127.0.0.1/::1) only — external hosts cannot reach it!"
                add_cause "Service on port ${CHECK_PORT} is bound to loopback (127.0.0.1) instead of 0.0.0.0."
                add_fix "Reconfigure the service to listen on 0.0.0.0:${CHECK_PORT}."
            fi
        else
            log_fail "Nothing is listening on ${CHECK_PORT}/${CHECK_PROTO} locally."
            add_cause "No local service is listening on ${CHECK_PORT}/${CHECK_PROTO} (connections will be REFUSED)."
            add_fix "Start the service on port ${CHECK_PORT} or verify its configured port."
        fi
    fi

    add_fix "Reminder: On cloud/VPS hosts, also ensure your provider's external Security Group / Cloud Firewall allows inbound ${CHECK_PORT}/${CHECK_PROTO}."
}

render_report() {
    local total=$(( PASS_COUNT + WARN_COUNT + FAIL_COUNT ))
    local score=100
    (( total > 0 )) && score=$(( (PASS_COUNT * 100 + WARN_COUNT * 50) / total ))
    local status="HEALTHY"
    (( FAIL_COUNT > 0 || score < 60 )) && status="CRITICAL"
    (( FAIL_COUNT == 0 && (WARN_COUNT > 0 || score < 90) )) && status="DEGRADED"

    if [[ "$OUTPUT_JSON" == true ]]; then
        printf "{\n  \"doctor\": \"firewall\",\n  \"version\": \"%s\",\n  \"os\": \"%s\",\n  \"port\": \"%s\",\n  \"proto\": \"%s\",\n  \"score\": %d,\n  \"status\": \"%s\",\n  \"counts\": {\"pass\": %d, \"warn\": %d, \"fail\": %d},\n  \"root_causes\": [" \
            "$SCRIPT_VERSION" "$OS_TYPE" "$(json_escape "$CHECK_PORT")" "$(json_escape "$CHECK_PROTO")" "$score" "$status" "$PASS_COUNT" "$WARN_COUNT" "$FAIL_COUNT"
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

    section "Firewall Health Summary"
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
    if [[ "$OUTPUT_JSON" == false ]]; then
        echo "${C_CYAN}${C_BOLD}Firewall Doctor v${SCRIPT_VERSION}${C_RESET}"
    fi
    check_privileges
    check_ufw_and_firewalld
    check_kernel_tables
    check_fail2ban
    check_port_listener_correlation
    render_report
}

main "$@"
