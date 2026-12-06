#!/usr/bin/env bash
# ==============================================================================
# network-doctor.sh - Comprehensive Local Network, Routing & Firewall Doctor
# ==============================================================================
# Diagnoses local host networking end-to-end: interfaces/link state/MTU,
# IPv4/IPv6 addressing, default gateway & routing table, ARP/neighbor cache,
# VPN/tunnel interfaces, proxy env vars, listening ports, OS firewall state,
# and gateway/internet packet loss & latency.
#
# Usage:
#   ./network-doctor.sh [OPTIONS]
#
# Options:
#   -t, --target <host>      Optional remote host/IP to test route & latency
#   -p, --port <port>        Optional local TCP port to check if listening
#       --non-interactive    Skip any interactive prompts
#       --json               Output machine-readable JSON report
#       --no-color           Disable colored terminal output
#   -h, --help               Show this help message
# ==============================================================================

set -uo pipefail

SCRIPT_VERSION="1.0.0"
OS_TYPE="$(uname -s)"
TARGET_HOST=""
CHECK_PORT=""
NON_INTERACTIVE=false
OUTPUT_JSON=false
USE_COLOR=true

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0
declare -a CHECKS=()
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

record() {
    local status="$1" section_name="$2" msg="$3"
    CHECKS+=("${section_name}"$'\x1f'"${status}"$'\x1f'"${msg//$'\n'/ }")
    case "$status" in
        PASS) ((PASS_COUNT++)) || true ;;
        WARN) ((WARN_COUNT++)) || true ;;
        FAIL) ((FAIL_COUNT++)) || true ;;
    esac
}

CURRENT_SEC="General"
section() {
    CURRENT_SEC="$1"
    [[ "$OUTPUT_JSON" == true ]] && return 0
    echo ""
    echo "${C_BLUE}${C_BOLD}=== $* ===${C_RESET}"
}
log_info() { [[ "$OUTPUT_JSON" == false ]] && echo "${C_CYAN}[INFO]${C_RESET}  $*"; }
log_pass() { [[ "$OUTPUT_JSON" == false ]] && echo "${C_GREEN}[PASS]${C_RESET}  $*"; record "PASS" "$CURRENT_SEC" "$*"; }
log_warn() { [[ "$OUTPUT_JSON" == false ]] && echo "${C_YELLOW}[WARN]${C_RESET}  $*"; record "WARN" "$CURRENT_SEC" "$*"; }
log_fail() { [[ "$OUTPUT_JSON" == false ]] && echo "${C_RED}[FAIL]${C_RESET}  $*"; record "FAIL" "$CURRENT_SEC" "$*"; }

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
    s="${s//$'\t'/\\t}"; s="${s//$'\r'/\\r}"; s="${s//$'\n'/\\n}"
    printf "%s" "$s"
}

show_help() {
    cat <<EOF
Network Doctor v${SCRIPT_VERSION} - Local Host Network, Routing & Firewall Diagnostics

Usage:
  $(basename "$0") [OPTIONS]

Options:
  -t, --target <host>      Optional remote host/IP to test route & latency
  -p, --port <port>        Optional local TCP port to check if listening
      --non-interactive    Skip interactive prompts
      --json               Emit JSON report
      --no-color           Disable ANSI colors
  -h, --help               Show this help message
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -t|--target) TARGET_HOST="${2:-}"; shift 2 ;;
            -p|--port)   CHECK_PORT="${2:-}"; shift 2 ;;
            --non-interactive) NON_INTERACTIVE=true; shift ;;
            --json)      OUTPUT_JSON=true; shift ;;
            --no-color)  USE_COLOR=false; shift ;;
            -h|--help)   show_help; exit 0 ;;
            *) echo "Unknown option: $1" >&2; exit 1 ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# Checks
# ------------------------------------------------------------------------------
check_interfaces() {
    section "1. Network Interfaces, Link State & MTU"
    if [[ "$OS_TYPE" == "Darwin" ]]; then
        local active_ifaces
        active_ifaces="$(ifconfig -u 2>/dev/null | awk '/^[a-z0-9]+: /{gsub(":","",$1); print $1}' | grep -v '^lo' || true)"
        if [[ -z "$active_ifaces" ]]; then
            log_fail "No active non-loopback network interfaces found."
            add_cause "All non-loopback network interfaces are down."
            add_fix "Enable Wi-Fi or Ethernet in System Settings or via 'ifconfig <iface> up'."
        else
            log_pass "Active interface(s): $(echo "$active_ifaces" | tr '\n' ' ')"
        fi
        return 0
    fi

    if ! command_exists ip; then
        log_warn "'ip' command not found; skipping detailed interface check."
        return 0
    fi

    local up_ifaces
    up_ifaces="$(ip -o link show up 2>/dev/null | awk -F': ' '{print $2}' | cut -d@ -f1 | grep -v '^lo$' || true)"
    if [[ -z "$up_ifaces" ]]; then
        log_fail "No UP non-loopback network interfaces found."
        add_cause "No active physical or virtual network interface is UP."
        add_fix "Bring up an interface (e.g. 'sudo ip link set <iface> up' or check NetworkManager)."
    else
        log_pass "UP non-loopback interface(s): $(echo "$up_ifaces" | tr '\n' ' ')"
    fi

    local ipv4_addrs
    ipv4_addrs="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $2"="$4}' | tr '\n' ' ' || true)"
    if [[ -z "$ipv4_addrs" ]]; then
        log_warn "No global IPv4 address assigned to any interface."
        add_cause "Host has no global/LAN IPv4 address (DHCP failure or disconnected)."
        add_fix "Renew DHCP lease ('sudo dhclient' or 'nmcli device reapply <iface>')."
    else
        log_pass "Assigned IPv4 address(es): ${ipv4_addrs}"
    fi

    # Check non-standard MTU (< 1280 or > 1500)
    local bad_mtu
    bad_mtu="$(ip -o link show up 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="mtu") print $2, $(i+1)}' | awk '$1 !~ /^lo/ && ($2 < 1280 || $2 > 1500)' || true)"
    if [[ -n "$bad_mtu" ]]; then
        log_warn "Non-standard MTU detected (can cause stalled TLS/SSH packets): $(echo "$bad_mtu" | tr '\n' ';')"
        add_fix "If connections stall after handshake, test lowering MTU (e.g. 'sudo ip link set dev <iface> mtu 1400')."
    fi
}

DEFAULT_GW=""
check_routing_and_gateway() {
    section "2. Default Gateway, Routing & ARP Cache"
    if [[ "$OS_TYPE" == "Darwin" ]]; then
        DEFAULT_GW="$(route -n get default 2>/dev/null | awk '/gateway:/{print $2; exit}' || true)"
    elif command_exists ip; then
        DEFAULT_GW="$(ip route show default 2>/dev/null | awk '/default/{print $3; exit}' || true)"
    fi

    if [[ -z "$DEFAULT_GW" ]]; then
        log_fail "No default gateway configured!"
        add_cause "Missing default route (cannot reach external networks)."
        add_fix "Check DHCP/router or add default route ('sudo ip route add default via <gateway-ip>')."
    else
        log_pass "Default gateway: ${DEFAULT_GW}"
    fi

    if command_exists ip; then
        local vpn_ifaces
        vpn_ifaces="$(ip -o link show up 2>/dev/null | awk -F': ' '{print $2}' | grep -E '^(tun|tap|wg|tailscale|zt|ppp)' || true)"
        if [[ -n "$vpn_ifaces" ]]; then
            log_info "Active VPN/tunnel interface(s): $(echo "$vpn_ifaces" | tr '\n' ' ')"
        fi

        local failed_arp
        failed_arp="$(ip neigh show 2>/dev/null | grep -c 'FAILED' || true)"
        if (( failed_arp > 0 )); then
            log_warn "${failed_arp} neighbor/ARP entries in FAILED state."
        else
            log_pass "ARP/neighbor cache has no FAILED entries."
        fi
    fi

    if [[ -n "$TARGET_HOST" ]] && command_exists ip; then
        local r_out
        r_out="$(ip route get "$TARGET_HOST" 2>&1 || true)"
        if echo "$r_out" | grep -qiE "unreachable|invalid|network is unreachable"; then
            log_fail "No route to target '${TARGET_HOST}': ${r_out}"
            add_cause "No local route to '${TARGET_HOST}'."
        else
            log_info "Route to '${TARGET_HOST}': $(printf "%s" "$r_out" | head -n1)"
        fi
    fi
}

check_proxy_env() {
    section "3. Proxy Environment Configuration"
    local found_proxy=false
    local var
    for var in HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy; do
        if [[ -n "${!var:-}" ]]; then
            log_info "${var}=${!var}"
            found_proxy=true
        fi
    done
    if [[ "$found_proxy" == false ]]; then
        log_pass "No proxy environment variables set."
    else
        log_warn "Proxy variables are active; verify proxy is reachable if connections fail."
    fi
}

check_listening_ports() {
    section "4. Listening Sockets & Ports"
    local listen_count=0
    if command_exists ss; then
        listen_count="$(ss -tln 2>/dev/null | grep -c '^LISTEN' || true)"
        log_info "Listening TCP sockets: ${listen_count}"
        if [[ -n "$CHECK_PORT" ]]; then
            if ss -tln 2>/dev/null | grep -qE ":${CHECK_PORT}[[:space:]]"; then
                log_pass "Local TCP port ${CHECK_PORT} IS listening."
            else
                log_fail "Nothing is listening on local TCP port ${CHECK_PORT}."
                add_cause "No local service is listening on TCP port ${CHECK_PORT}."
                add_fix "Start the service expected on port ${CHECK_PORT} and verify with 'sudo ss -tlnp | grep ${CHECK_PORT}'."
            fi
        fi
    elif command_exists lsof; then
        listen_count="$(lsof -iTCP -sTCP:LISTEN -nP 2>/dev/null | tail -n +2 | wc -l | tr -d ' ')"
        log_info "Listening TCP sockets: ${listen_count}"
        if [[ -n "$CHECK_PORT" ]]; then
            if lsof -iTCP:"$CHECK_PORT" -sTCP:LISTEN -nP >/dev/null 2>&1; then
                log_pass "Local TCP port ${CHECK_PORT} IS listening."
            else
                log_fail "Nothing is listening on local TCP port ${CHECK_PORT}."
                add_cause "No local service is listening on TCP port ${CHECK_PORT}."
            fi
        fi
    else
        log_warn "Neither 'ss' nor 'lsof' is installed."
    fi
}

check_firewall() {
    section "5. Local OS Firewall State"
    local any_fw=false
    if command_exists ufw; then
        any_fw=true
        local ufw_st
        ufw_st="$(ufw status 2>/dev/null || sudo -n ufw status 2>/dev/null || echo "permission-denied")"
        if echo "$ufw_st" | grep -qi "Status: active"; then
            log_info "UFW is ACTIVE."
            if [[ -n "$CHECK_PORT" ]] && ! echo "$ufw_st" | grep -qE "(^|[[:space:]])${CHECK_PORT}(/tcp)?[[:space:]].*ALLOW"; then
                log_warn "UFW is active and port ${CHECK_PORT} does not appear explicitly allowed."
                add_fix "Allow port ${CHECK_PORT}: sudo ufw allow ${CHECK_PORT}/tcp"
            fi
        elif echo "$ufw_st" | grep -qi "Status: inactive"; then
            log_pass "UFW is inactive."
        else
            log_info "UFW installed (run with sudo to inspect rules)."
        fi
    fi

    if command_exists firewall-cmd; then
        any_fw=true
        if firewall-cmd --state >/dev/null 2>&1; then
            log_info "firewalld is ACTIVE."
        else
            log_pass "firewalld is inactive."
        fi
    fi

    if [[ "$any_fw" == false ]]; then
        log_info "No ufw/firewalld frontend detected (raw iptables/nftables may still apply)."
    fi
}

check_connectivity_ping() {
    section "6. Gateway & Internet Reachability"
    if ! command_exists ping; then
        log_warn "'ping' not installed; skipping ICMP latency checks."
        return 0
    fi

    local ping_flag="-W 2"
    [[ "$OS_TYPE" == "Darwin" ]] && ping_flag="-W 2000"

    if [[ -n "$DEFAULT_GW" ]]; then
        if ping -c 2 $ping_flag "$DEFAULT_GW" >/dev/null 2>&1; then
            log_pass "Default gateway (${DEFAULT_GW}) responds to ICMP."
        else
            log_warn "Default gateway (${DEFAULT_GW}) did not respond to ICMP (may drop ICMP or local link is broken)."
        fi
    fi

    local probe_ip="${TARGET_HOST:-1.1.1.1}"
    local ping_out
    if ping_out="$(ping -c 3 $ping_flag "$probe_ip" 2>&1)"; then
        local rtt
        rtt="$(printf "%s\n" "$ping_out" | tail -n1)"
        log_pass "ICMP reachability to ${probe_ip} OK (${rtt})."
    else
        log_warn "ICMP ping to ${probe_ip} failed (either offline/sandboxed or ICMP is blocked)."
        add_fix "If internet is expected, test DNS/TCP with connectivity-doctor.sh or dns-doctor.sh."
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
        printf "{\n  \"doctor\": \"network\",\n  \"version\": \"%s\",\n  \"os\": \"%s\",\n  \"score\": %d,\n  \"status\": \"%s\",\n  \"counts\": {\"pass\": %d, \"warn\": %d, \"fail\": %d},\n  \"root_causes\": [" \
            "$SCRIPT_VERSION" "$OS_TYPE" "$score" "$status" "$PASS_COUNT" "$WARN_COUNT" "$FAIL_COUNT"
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

    section "Network Health Summary"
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
        echo "${C_CYAN}${C_BOLD}Network Doctor v${SCRIPT_VERSION}${C_RESET}"
    fi
    check_interfaces
    check_routing_and_gateway
    check_proxy_env
    check_listening_ports
    check_firewall
    check_connectivity_ping
    render_report
}

main "$@"
