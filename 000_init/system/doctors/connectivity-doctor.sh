#!/usr/bin/env bash
# ==============================================================================
# connectivity-doctor.sh - Multi-Protocol Machine Connectivity & Git Clone Doctor
# ==============================================================================
# Diagnoses connectivity between machines across protocols (TCP/Telnet, HTTP,
# HTTPS, SSH, and Git clone URLs including custom ports), identifies the exact
# failing layer (DNS, routing/VPN, firewall/port, TLS/proxy, SSH/auth, or Git
# URL format), and provides concrete, copy-pasteable fixes.
#
# Usage:
#   ./connectivity-doctor.sh [OPTIONS]
#
# Options:
#   -t, --targets <list>     Comma/space-separated hosts, host:port, or URLs
#   -H, --host <target>      Add a single host, host:port, or URL (repeatable)
#   -p, --port <port>        Override/add custom port for bare host targets
#   -P, --protocols <list>   Comma-separated protocols: auto,all,tcp,http,https,ssh,git
#                            (default: auto)
#       --timeout <sec>      Network probe timeout in seconds (default: 5)
#       --non-interactive    Skip interactive prompts
#       --json               Output machine-readable JSON summary
#       --no-color           Disable ANSI colors
#   -h, --help               Show this help message
# ==============================================================================

set -uo pipefail

SCRIPT_VERSION="1.0.0"
PROTOCOLS_REQ="auto"       # auto | all | comma-separated subset
OVERRIDE_PORT=""
PROBE_TIMEOUT=5
NON_INTERACTIVE=false
OUTPUT_JSON=false
USE_COLOR=true

declare -a TARGETS=()
declare -a MATRIX_ROWS=()
declare -a ROOT_CAUSES=()
declare -a PROPOSED_FIXES=()

# Current target parsed state
T_RAW=""
T_PROTO=""
T_USER=""
T_HOST=""
T_PORT=""
T_PATH=""
T_IS_GIT=false
T_RESOLVED_IP=""
T_IP_CLASS=""

# Per-protocol statuses for current target
ST_DNS="UNTESTED"
ST_ROUTE="UNTESTED"
ST_TCP="UNTESTED"
ST_HTTP="UNTESTED"
ST_HTTPS="UNTESTED"
ST_SSH="UNTESTED"
ST_GIT="UNTESTED"

# Colors
C_RESET="" C_BOLD="" C_DIM="" C_RED="" C_GREEN="" C_YELLOW="" C_BLUE="" C_CYAN=""

setup_colors() {
    if [[ "$USE_COLOR" == true && "$OUTPUT_JSON" == false && -t 1 ]]; then
        C_RESET=$'\033[0m'
        C_BOLD=$'\033[1m'
        C_DIM=$'\033[2m'
        C_RED=$'\033[0;31m'
        C_GREEN=$'\033[0;32m'
        C_YELLOW=$'\033[0;33m'
        C_BLUE=$'\033[0;34m'
        C_CYAN=$'\033[0;36m'
    fi
}

command_exists() { command -v "$1" >/dev/null 2>&1; }

log_info()  { [[ "$OUTPUT_JSON" == false ]] && echo "${C_CYAN}[INFO]${C_RESET}  $*"; }
log_pass()  { [[ "$OUTPUT_JSON" == false ]] && echo "${C_GREEN}[PASS]${C_RESET}  $*"; }
log_warn()  { [[ "$OUTPUT_JSON" == false ]] && echo "${C_YELLOW}[WARN]${C_RESET}  $*"; }
log_fail()  { [[ "$OUTPUT_JSON" == false ]] && echo "${C_RED}[FAIL]${C_RESET}  $*"; }
log_cause() { [[ "$OUTPUT_JSON" == false ]] && echo "        ${C_DIM}Cause: $*${C_RESET}"; }
log_fix()   { [[ "$OUTPUT_JSON" == false ]] && echo "${C_GREEN}  -> Fix:${C_RESET} $*"; }

section() {
    [[ "$OUTPUT_JSON" == true ]] && return 0
    echo ""
    echo "${C_BLUE}${C_BOLD}=== $* ===${C_RESET}"
}

add_unique_item() {
    local -n arr_ref="$1"
    local val="$2"
    local item
    for item in "${arr_ref[@]+"${arr_ref[@]}"}"; do
        [[ "$item" == "$val" ]] && return 0
    done
    arr_ref+=("$val")
}

add_root_cause()   { add_unique_item ROOT_CAUSES "$1"; }
add_proposed_fix() { add_unique_item PROPOSED_FIXES "$1"; }

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\t'/\\t}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\n'/\\n}"
    printf "%s" "$s"
}

show_help() {
    cat <<EOF
Connectivity Doctor v${SCRIPT_VERSION} - Multi-Protocol & Git Clone Diagnostic Tool

Usage:
  $(basename "$0") [OPTIONS]

Options:
  -t, --targets <list>     Comma/space-separated hosts, host:port, or URLs
  -H, --host <target>      Add a single host, host:port, or URL (repeatable)
  -p, --port <port>        Custom port for bare host targets (e.g., 2222)
  -P, --protocols <list>   Protocols to test: auto, all, or comma list of:
                           tcp, http, https, ssh, git (default: auto)
      --timeout <sec>      Probe timeout in seconds (default: 5)
      --non-interactive    Skip interactive prompts
      --json               Emit JSON summary report
      --no-color           Disable colored terminal output
  -h, --help               Show this help message

Examples:
  $(basename "$0")
  $(basename "$0") -t "github.com,github.example.com:2222"
  $(basename "$0") -H ssh://git@git.example.com:2222/team/repo.git
  $(basename "$0") -H git.example.com -p 2222 -P tcp,ssh,https
  $(basename "$0") -t "10.0.0.5:8080,https://api.example.com" --json
EOF
}

add_targets_from_string() {
    local raw="$1"
    local normalized="${raw//,/ }"
    local item
    for item in $normalized; do
        [[ -n "$item" ]] && TARGETS+=("$item")
    done
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -t|--targets)
                [[ -z "${2:-}" ]] && { echo "Missing value for $1" >&2; exit 1; }
                add_targets_from_string "$2"
                shift 2
                ;;
            -H|--host|--url)
                [[ -z "${2:-}" ]] && { echo "Missing value for $1" >&2; exit 1; }
                TARGETS+=("$2")
                shift 2
                ;;
            -p|--port)
                OVERRIDE_PORT="${2:-}"
                shift 2
                ;;
            -P|--protocols)
                PROTOCOLS_REQ="${2:-auto}"
                shift 2
                ;;
            --timeout)
                PROBE_TIMEOUT="${2:-5}"
                shift 2
                ;;
            --non-interactive)
                NON_INTERACTIVE=true
                shift
                ;;
            --json)
                OUTPUT_JSON=true
                shift
                ;;
            --no-color)
                USE_COLOR=false
                shift
                ;;
            -h|--help)
                show_help
                exit 0
                ;;
            *)
                if [[ "$1" != -* ]]; then
                    add_targets_from_string "$1"
                    shift
                else
                    echo "Unknown option: $1" >&2
                    exit 1
                fi
                ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# Target Parsing & IP Classification
# ------------------------------------------------------------------------------
is_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS='.'
    local -a octets
    read -ra octets <<< "$ip"
    local o
    for o in "${octets[@]}"; do
        [[ "$o" =~ ^(0|[1-9][0-9]{0,2})$ ]] || return 1
        (( 10#$o >= 0 && 10#$o <= 255 )) || return 1
    done
    return 0
}

classify_ip() {
    local ip="$1"
    if [[ "$ip" == *:* ]]; then
        printf "ipv6"
        return 0
    fi
    if ! is_ipv4 "$ip"; then
        printf "unknown"
        return 0
    fi
    local IFS='.'
    local -a o
    read -ra o <<< "$ip"
    local a=$((10#${o[0]})) b=$((10#${o[1]}))
    if (( a == 127 )); then
        printf "loopback"
    elif (( a == 10 )) || (( a == 172 && b >= 16 && b <= 31 )) || (( a == 192 && b == 168 )); then
        printf "private (RFC1918)"
    elif (( a == 100 && b >= 64 && b <= 127 )); then
        printf "cgnat (RFC6598)"
    elif (( a == 169 && b == 254 )); then
        printf "link-local"
    elif (( a == 0 || a >= 224 )); then
        printf "reserved/multicast"
    else
        printf "public"
    fi
}

parse_target() {
    local raw="$1"
    raw="${raw#"${raw%%[![:space:]]*}"}"
    raw="${raw%"${raw##*[![:space:]]}"}"

    T_RAW="$raw"
    T_PROTO="unknown"
    T_USER=""
    T_HOST=""
    T_PORT=""
    T_PATH=""
    T_IS_GIT=false

    if [[ "$raw" =~ ^https://([^/@]+@)?([^/:]+)(:([0-9]+))?(/.*)?$ ]]; then
        T_PROTO="https"
        T_HOST="${BASH_REMATCH[2]}"
        T_PORT="${BASH_REMATCH[4]:-443}"
        T_PATH="${BASH_REMATCH[5]#/}"
    elif [[ "$raw" =~ ^http://([^/@]+@)?([^/:]+)(:([0-9]+))?(/.*)?$ ]]; then
        T_PROTO="http"
        T_HOST="${BASH_REMATCH[2]}"
        T_PORT="${BASH_REMATCH[4]:-80}"
        T_PATH="${BASH_REMATCH[5]#/}"
    elif [[ "$raw" =~ ^ssh://(([^@]+)@)?([^/:]+)(:([0-9]+))?(/.*)?$ ]]; then
        T_PROTO="ssh"
        T_USER="${BASH_REMATCH[2]:-git}"
        T_HOST="${BASH_REMATCH[3]}"
        T_PORT="${BASH_REMATCH[5]:-22}"
        T_PATH="${BASH_REMATCH[6]#/}"
    elif [[ "$raw" =~ ^telnet://([^/:]+)(:([0-9]+))?(/.*)?$ ]]; then
        T_PROTO="tcp"
        T_HOST="${BASH_REMATCH[1]}"
        T_PORT="${BASH_REMATCH[3]:-23}"
    elif [[ "$raw" =~ ^git://([^/:]+)(:([0-9]+))?/(.+)$ ]]; then
        T_PROTO="git"
        T_HOST="${BASH_REMATCH[1]}"
        T_PORT="${BASH_REMATCH[3]:-9418}"
        T_PATH="${BASH_REMATCH[4]}"
        T_IS_GIT=true
    elif [[ "$raw" =~ ^(([^@]+)@)?([^/:]+):([0-9]+)$ ]]; then
        # host:port or user@host:port
        T_PROTO="hostport"
        T_USER="${BASH_REMATCH[2]:-}"
        T_HOST="${BASH_REMATCH[3]}"
        T_PORT="${BASH_REMATCH[4]}"
    elif [[ "$raw" =~ ^(([^@]+)@)?([^:]+):([^/].*)$ ]]; then
        # SCP-style git@host:org/repo.git (note: if path starts with digits/repo, invalid port warning checked later)
        T_PROTO="ssh"
        T_USER="${BASH_REMATCH[2]:-git}"
        T_HOST="${BASH_REMATCH[3]}"
        T_PORT="22"
        T_PATH="${BASH_REMATCH[4]}"
        T_IS_GIT=true
    elif [[ "$raw" =~ ^[^/:[:space:]]+$ ]]; then
        T_PROTO="host"
        T_HOST="$raw"
        T_PORT="${OVERRIDE_PORT:-}"
    fi

    if [[ -n "$T_PATH" && "$T_PATH" == *.git* ]] || [[ "$T_USER" == "git" ]]; then
        T_IS_GIT=true
    fi
    if [[ -n "$OVERRIDE_PORT" && -z "$T_PORT" ]]; then
        T_PORT="$OVERRIDE_PORT"
    fi
}

should_test_proto() {
    local proto="$1"
    if [[ "$PROTOCOLS_REQ" == "all" ]]; then
        return 0
    fi
    if [[ "$PROTOCOLS_REQ" != "auto" ]]; then
        [[ ",${PROTOCOLS_REQ}," == *",${proto},"* ]] && return 0 || return 1
    fi

    # Auto selection based on parsed target
    case "$proto" in
        tcp) return 0 ;;
        ssh)
            [[ "$T_PROTO" == "ssh" || "$T_PROTO" == "host" || "$T_PROTO" == "hostport" || "$T_IS_GIT" == true ]] && return 0
            return 1
            ;;
        https)
            [[ "$T_PROTO" == "https" || "$T_PROTO" == "host" || "$T_PROTO" == "hostport" || "$T_IS_GIT" == true ]] && return 0
            return 1
            ;;
        http)
            [[ "$T_PROTO" == "http" ]] && return 0
            return 1
            ;;
        git)
            [[ "$T_IS_GIT" == true || "$T_PROTO" == "git" ]] && return 0
            return 1
            ;;
    esac
    return 1
}

# ------------------------------------------------------------------------------
# Layer 1 & 2: DNS, Routing, VPN & Path Diagnostics
# ------------------------------------------------------------------------------
check_dns_layer() {
    ST_DNS="FAIL"
    T_RESOLVED_IP=""
    T_IP_CLASS="unknown"

    if is_ipv4 "$T_HOST" || [[ "$T_HOST" == *:* ]]; then
        T_RESOLVED_IP="$T_HOST"
        T_IP_CLASS="$(classify_ip "$T_RESOLVED_IP")"
        ST_DNS="OK"
        log_pass "Target '$T_HOST' is an IP address (${T_IP_CLASS})."
        return 0
    fi

    if command_exists getent; then
        T_RESOLVED_IP="$(getent ahosts "$T_HOST" 2>/dev/null | awk '{print $1; exit}')"
    elif command_exists python3; then
        T_RESOLVED_IP="$(python3 -c "import socket,sys; print(socket.gethostbyname(sys.argv[1]))" "$T_HOST" 2>/dev/null || true)"
    elif command_exists dig; then
        T_RESOLVED_IP="$(dig +short +time=2 "$T_HOST" 2>/dev/null | head -n1)"
    fi

    if [[ -n "$T_RESOLVED_IP" ]]; then
        T_IP_CLASS="$(classify_ip "$T_RESOLVED_IP")"
        ST_DNS="OK"
        log_pass "DNS resolved '${T_HOST}' -> ${T_RESOLVED_IP} (${T_IP_CLASS})."
        return 0
    fi

    log_fail "DNS could not resolve '${T_HOST}'."

    # Deep DNS diagnostics
    if [[ -f /etc/hosts ]] && grep -qiF "$T_HOST" /etc/hosts 2>/dev/null; then
        log_info "/etc/hosts entry: $(grep -iF "$T_HOST" /etc/hosts | head -n1)"
    fi
    if [[ -f /etc/resolv.conf ]]; then
        local ns
        ns="$(awk '/^nameserver /{printf $2" "}' /etc/resolv.conf 2>/dev/null || true)"
        log_info "Configured DNS servers: ${ns:-<none>}"
    fi

    local gen_ok=false
    if command_exists getent && getent ahosts "github.com" >/dev/null 2>&1; then
        gen_ok=true
    elif command_exists python3 && python3 -c "import socket; socket.getaddrinfo('github.com', 443)" >/dev/null 2>&1; then
        gen_ok=true
    fi

    if [[ "$gen_ok" == false ]]; then
        log_cause "System-wide DNS is unreachable (even 'github.com' failed to resolve)."
        add_root_cause "System DNS / internet connectivity is down for '${T_HOST}'."
        add_proposed_fix "Check Wi-Fi/Ethernet, VPN, or /etc/resolv.conf nameservers (e.g., 1.1.1.1 / 8.8.8.8)."
    else
        log_cause "General DNS works, so '${T_HOST}' is either misspelled, missing a DNS record, or an internal/VPN-only hostname."
        add_root_cause "Hostname '${T_HOST}' failed DNS resolution (typo, NXDOMAIN, or missing VPN/split-DNS)."
        add_proposed_fix "Verify spelling of '${T_HOST}', connect your VPN if internal, or test directly with the server's IP address."
        if command_exists dig; then
            local pub_ans
            pub_ans="$(dig +short +time=2 +tries=1 @1.1.1.1 "$T_HOST" 2>/dev/null || true)"
            if [[ -n "$pub_ans" ]]; then
                log_warn "Public DNS (1.1.1.1) resolves '${T_HOST}' -> ${pub_ans} (local DNS cache/resolver issue)."
                add_proposed_fix "Flush local DNS cache or use IP ${pub_ans} directly."
            fi
        fi
    fi
    return 1
}

check_routing_layer() {
    ST_ROUTE="OK"
    local ip="$T_RESOLVED_IP"

    if [[ "$T_IP_CLASS" == "private (RFC1918)" || "$T_IP_CLASS" == "cgnat (RFC6598)" || "$T_IP_CLASS" == "link-local" ]]; then
        log_warn "IP ${ip} is ${T_IP_CLASS} — only reachable on the same LAN, VPC, or VPN."
    elif [[ "$T_IP_CLASS" == "reserved/multicast" ]]; then
        ST_ROUTE="FAIL"
        log_fail "IP ${ip} is in a reserved/multicast range."
        add_root_cause "Target IP ${ip} is ${T_IP_CLASS} and not routable."
        return 1
    fi

    if command_exists ip; then
        local r_out
        r_out="$(ip route get "$ip" 2>&1 || true)"
        if echo "$r_out" | grep -qiE "unreachable|network is unreachable|invalid"; then
            ST_ROUTE="FAIL"
            log_fail "No local network route to ${ip}: ${r_out}"
            add_root_cause "No local route to ${ip}."
            add_proposed_fix "Check your default gateway, network interface, or VPN connection."
            return 1
        elif [[ -n "$r_out" ]]; then
            local line1
            line1="$(printf "%s" "$r_out" | head -n1 | tr -s ' ')"
            log_info "Route to ${ip}: ${line1}"
            if [[ "$line1" =~ dev[[:space:]]+(tun|tap|wg|tailscale|zt|ppp) ]]; then
                log_warn "Traffic routes via VPN/tunnel interface (${BASH_REMATCH[1]}*)."
            fi
        fi
    elif [[ "$(uname -s)" == "Darwin" ]] && command_exists route; then
        local r_out
        r_out="$(route -n get "$ip" 2>&1 || true)"
        if echo "$r_out" | grep -qiE "not in table|no route"; then
            ST_ROUTE="FAIL"
            log_fail "No local route to ${ip}."
            add_root_cause "No local route to ${ip}."
            return 1
        fi
    fi

    if command_exists ping; then
        local ping_rc=1
        if [[ "$(uname -s)" == "Darwin" ]]; then
            ping -c 1 -W 2000 "$ip" >/dev/null 2>&1 && ping_rc=0
        else
            ping -c 1 -W 2 "$ip" >/dev/null 2>&1 && ping_rc=0
        fi
        if [[ $ping_rc -eq 0 ]]; then
            log_pass "ICMP ping to ${ip} succeeded."
        else
            log_info "ICMP ping to ${ip} had no reply (many hosts/firewalls drop ICMP)."
        fi
    fi
    return 0
}

# ------------------------------------------------------------------------------
# Layer 3+: Multi-Protocol Probes (TCP/Telnet, HTTP, HTTPS, SSH, Git)
# ------------------------------------------------------------------------------
probe_tcp_socket() {
    local host="$1" port="$2" grab_banner="${3:-false}"
    if command_exists python3; then
        python3 -c "
import socket, sys, errno
host, port, grab = sys.argv[1], int(sys.argv[2]), sys.argv[3] == 'true'
timeout = int(sys.argv[4])
infos = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
last_rc = 1
for fam, stype, proto, _, sa in infos:
    s = socket.socket(fam, stype, proto)
    s.settimeout(timeout)
    try:
        s.connect(sa)
        if grab:
            s.settimeout(2)
            try:
                data = s.recv(128)
                if data:
                    print('BANNER:' + data.decode('utf-8', 'replace').strip().replace('\n', ' '))
            except Exception:
                pass
        s.close()
        sys.exit(0)
    except ConnectionRefusedError:
        last_rc = 2
    except OSError as e:
        last_rc = 3 if e.errno in (errno.ENETUNREACH, errno.EHOSTUNREACH) else 1
    finally:
        s.close()
sys.exit(last_rc)
" "$host" "$port" "$grab_banner" "$PROBE_TIMEOUT" 2>/dev/null
        return $?
    elif command_exists nc; then
        local out rc
        out="$(nc -z -w "$PROBE_TIMEOUT" "$host" "$port" 2>&1)"
        rc=$?
        [[ $rc -eq 0 ]] && return 0
        echo "$out" | grep -qi "refused" && return 2
        echo "$out" | grep -qiE "no route|unreachable" && return 3
        return 1
    elif timeout "$PROBE_TIMEOUT" bash -c "exec 3<>/dev/tcp/${host}/${port}" 2>/dev/null; then
        return 0
    fi
    return 1
}

check_tcp_telnet_layer() {
    local port="$1"
    [[ -z "$port" ]] && port="22"
    local banner_out="" rc=0
    banner_out="$(probe_tcp_socket "$T_RESOLVED_IP" "$port" "true")" || rc=$?

    case $rc in
        0)
            ST_TCP="OK"
            log_pass "TCP/Telnet connect to ${T_RESOLVED_IP}:${port} SUCCEEDED."
            if [[ "$banner_out" == BANNER:* ]]; then
                log_info "Service banner: ${banner_out#BANNER:}"
            fi
            return 0
            ;;
        2)
            ST_TCP="REFUSED"
            log_fail "TCP/Telnet connect to ${T_RESOLVED_IP}:${port} REFUSED."
            log_cause "Host is reachable, but nothing is listening on port ${port}."
            add_root_cause "Port ${port} refused connection on ${T_RESOLVED_IP} (service stopped or wrong port)."
            add_proposed_fix "Verify the service is running on port ${port} on ${T_HOST} (e.g. 'ss -tlnp | grep ${port}')."
            return 1
            ;;
        3)
            ST_TCP="UNREACHABLE"
            log_fail "Network unreachable to ${T_RESOLVED_IP}:${port}."
            add_root_cause "Network unreachable to ${T_RESOLVED_IP}:${port}."
            return 1
            ;;
        *)
            ST_TCP="TIMEOUT"
            log_fail "TCP/Telnet connect to ${T_RESOLVED_IP}:${port} TIMED OUT (${PROBE_TIMEOUT}s)."
            log_cause "Packets were dropped by a firewall, security group, ISP, or VPN."
            add_root_cause "Port ${port} timed out on ${T_RESOLVED_IP} (firewall/security group blocking port ${port})."
            add_proposed_fix "Allow inbound TCP/${port} on the target firewall/cloud security group, or disconnect VPN/proxy and retry."
            return 1
            ;;
    esac
}

check_http_or_https_layer() {
    local scheme="$1" port="$2"
    local url="${scheme}://${T_HOST}:${port}/${T_PATH}"
    local env_proxy git_proxy
    env_proxy="${HTTPS_PROXY:-${https_proxy:-${HTTP_PROXY:-${http_proxy:-}}}}"
    git_proxy="$(git config --get "${scheme}.proxy" 2>/dev/null || true)"

    if [[ -n "$env_proxy" || -n "$git_proxy" ]]; then
        log_info "Proxy active (${scheme}): env='${env_proxy:-none}', git='${git_proxy:-none}'"
    fi

    if [[ "$scheme" == "https" ]]; then
        local ssl_verify ssl_ca
        ssl_verify="$(git config --get http.sslVerify 2>/dev/null || echo "true")"
        ssl_ca="$(git config --get http.sslCAInfo 2>/dev/null || true)"
        [[ "$ssl_verify" == "false" ]] && log_warn "Git http.sslVerify is false (TLS verification disabled)."
        if [[ -n "$ssl_ca" && ! -f "$ssl_ca" ]]; then
            ST_HTTPS="TLS_FAIL"
            log_fail "Git http.sslCAInfo points to missing file: ${ssl_ca}"
            add_root_cause "http.sslCAInfo points to missing file '${ssl_ca}'."
            add_proposed_fix "Fix or unset http.sslCAInfo: git config --global --unset http.sslCAInfo"
            return 1
        fi
    fi

    if ! command_exists curl; then
        # Fallback to TCP probe
        local rc=0
        probe_tcp_socket "$T_RESOLVED_IP" "$port" "false" || rc=$?
        if [[ $rc -eq 0 ]]; then
            [[ "$scheme" == "https" ]] && ST_HTTPS="TCP_OK" || ST_HTTP="TCP_OK"
            log_pass "${scheme^^} port ${port} is open (curl not installed for full handshake)."
            return 0
        fi
        [[ "$scheme" == "https" ]] && ST_HTTPS="FAIL" || ST_HTTP="FAIL"
        log_fail "${scheme^^} port ${port} unreachable (TCP rc=${rc})."
        return 1
    fi

    local curl_out curl_rc=0
    curl_out="$(curl -sSIL -o /dev/null -w "code=%{http_code} ssl=%{ssl_verify_result}" --connect-timeout "$PROBE_TIMEOUT" "$url" 2>&1)" || curl_rc=$?

    if [[ $curl_rc -eq 0 ]]; then
        [[ "$scheme" == "https" ]] && ST_HTTPS="OK" || ST_HTTP="OK"
        log_pass "${scheme^^} ${T_HOST}:${port} responded (${curl_out})."
        return 0
    elif [[ $curl_rc -eq 60 || $curl_rc -eq 35 || $curl_rc -eq 77 ]]; then
        [[ "$scheme" == "https" ]] && ST_HTTPS="TLS_FAIL" || ST_HTTP="TLS_FAIL"
        log_fail "${scheme^^} TLS/SSL handshake failed on ${T_HOST}:${port} (curl exit ${curl_rc})."
        add_root_cause "TLS/SSL certificate verification failed for ${T_HOST}:${port}."
        add_proposed_fix "Configure your CA bundle: git config --global http.sslCAInfo /path/to/ca.crt (or use SSH if available)."
        return 1
    else
        [[ "$scheme" == "https" ]] && ST_HTTPS="FAIL" || ST_HTTP="FAIL"
        log_fail "${scheme^^} probe to ${T_HOST}:${port} failed (curl exit ${curl_rc})."
        add_root_cause "${scheme^^} connection to ${T_HOST}:${port} failed (curl exit ${curl_rc})."
        return 1
    fi
}

check_ssh_layer() {
    local port="$1" user="${T_USER:-git}"
    if ! command_exists ssh; then
        ST_SSH="NO_CLIENT"
        log_warn "OpenSSH client ('ssh') not installed."
        add_proposed_fix "Install OpenSSH client (e.g. 'sudo apt install openssh-client')."
        return 1
    fi

    # Check ssh-agent and local keys
    if ssh-add -l >/dev/null 2>&1; then
        local cnt
        cnt="$(ssh-add -l 2>/dev/null | wc -l | tr -d ' ')"
        log_info "ssh-agent has ${cnt} key(s) loaded."
    else
        log_warn "ssh-agent has no keys loaded (passphrase-protected keys will fail)."
        local first_key=""
        local kf
        for kf in "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa" "$HOME/.ssh/id_ecdsa"; do
            if [[ -f "$kf" ]]; then
                first_key="$kf"
                break
            fi
        done
        if [[ -n "$first_key" ]]; then
            add_proposed_fix "Load your local SSH key into ssh-agent: ssh-add ${first_key}"
        else
            add_proposed_fix "Generate an SSH keypair if needed: ssh-keygen -t ed25519 -C \"${USER:-user}@$(hostname)\""
        fi
    fi

    # If TCP already failed on this port, skip redundant ssh -T timeout and give targeted advice
    if [[ "$ST_TCP" == "REFUSED" ]]; then
        ST_SSH="NET_FAIL"
        log_fail "Skipping SSH handshake because TCP port ${port} on ${T_HOST} REFUSED connection."
        return 1
    elif [[ "$ST_TCP" == "TIMEOUT" || "$ST_TCP" == "UNREACHABLE" ]]; then
        ST_SSH="NET_FAIL"
        log_fail "Skipping SSH handshake because TCP port ${port} on ${T_HOST} is ${ST_TCP}."
        return 1
    fi

    local ssh_out ssh_rc=0
    ssh_out="$(ssh -T -p "$port" -o BatchMode=yes -o ConnectTimeout="$PROBE_TIMEOUT" "${user}@${T_HOST}" 2>&1)" || ssh_rc=$?

    if echo "$ssh_out" | grep -qiE "successfully authenticated|Welcome to|Hi .+! You've successfully"; then
        ST_SSH="OK"
        log_pass "SSH handshake & authentication to ${user}@${T_HOST}:${port} SUCCEEDED!"
        return 0
    elif echo "$ssh_out" | grep -qiE "Permission denied \(publickey"; then
        ST_SSH="AUTH_FAIL"
        log_fail "SSH reached ${T_HOST}:${port}, but server rejected your public key."
        add_root_cause "SSH key authentication rejected by ${T_HOST}:${port} (Permission denied)."
        add_proposed_fix "Verify key is loaded ('ssh-add -l') and uploaded to ${T_HOST}, or inspect with 'ssh -vvv -p ${port} ${user}@${T_HOST}'."
        return 1
    elif echo "$ssh_out" | grep -qiE "Host key verification failed|REMOTE HOST IDENTIFICATION HAS CHANGED"; then
        ST_SSH="HOSTKEY_FAIL"
        log_fail "SSH host key verification failed for ${T_HOST}:${port}."
        add_root_cause "Host key mismatch in ~/.ssh/known_hosts for [${T_HOST}]:${port}."
        add_proposed_fix "Refresh known_hosts: ssh-keygen -R \"[${T_HOST}]:${port}\" && ssh-keyscan -p ${port} ${T_HOST} >> ~/.ssh/known_hosts"
        return 1
    elif echo "$ssh_out" | grep -qi "Connection refused"; then
        ST_SSH="NET_FAIL"
        log_fail "SSH connection to ${T_HOST}:${port} was REFUSED."
        log_cause "Host ${T_RESOLVED_IP} is online, but nothing is listening on TCP port ${port}."
        add_root_cause "SSH port ${port} refused connection on ${T_HOST} (${T_RESOLVED_IP})."
        add_proposed_fix "On server ${T_RESOLVED_IP}, check what is listening: sudo ss -tlnp | grep -E 'sshd|gitea|gitlab|${port}'"
        return 1
    elif echo "$ssh_out" | grep -qiE "timed out|No route"; then
        ST_SSH="NET_FAIL"
        log_fail "SSH connection to ${T_HOST}:${port} TIMED OUT / unreachable."
        log_cause "Host ${T_RESOLVED_IP} is reachable, so a firewall/security group is likely blocking TCP port ${port}."
        add_root_cause "SSH port ${port} timed out on ${T_HOST} (${T_RESOLVED_IP}) — likely blocked by firewall."
        add_proposed_fix "Open inbound TCP/${port} in ${T_RESOLVED_IP}'s firewall (e.g. 'sudo ufw allow ${port}/tcp') and cloud security group."
        return 1
    else
        ST_SSH="FAIL"
        log_warn "SSH probe returned exit ${ssh_rc}: $(printf "%s" "$ssh_out" | head -n 2 | tr '\n' ' ')"
        add_proposed_fix "Run verbose SSH debug to see exact failure: ssh -vvv -p ${port} ${user}@${T_HOST}"
        return 1
    fi
}

probe_fallback_ports() {
    local primary_port="$1"
    local -a alt_ports=()
    [[ "$primary_port" != "22" ]]  && alt_ports+=(22)
    [[ "$primary_port" != "443" ]] && alt_ports+=(443)
    [[ "$primary_port" != "80" ]]  && alt_ports+=(80)

    local -a open_alts=()
    local p rc
    for p in "${alt_ports[@]}"; do
        rc=0
        probe_tcp_socket "$T_RESOLVED_IP" "$p" "false" >/dev/null || rc=$?
        if [[ $rc -eq 0 ]]; then
            open_alts+=("$p")
        fi
    done

    if (( ${#open_alts[@]} > 0 )); then
        log_pass "Alternative port(s) OPEN on ${T_HOST}: ${open_alts[*]}"
        local ap
        for ap in "${open_alts[@]}"; do
            if [[ "$ap" == "443" ]]; then
                add_proposed_fix "Port ${primary_port} failed, but HTTPS (443) is OPEN — try cloning via HTTPS: git clone https://${T_HOST}/<owner>/<repo>.git"
            elif [[ "$ap" == "22" ]]; then
                add_proposed_fix "Port ${primary_port} failed, but standard SSH (22) is OPEN — try: git clone ssh://${T_USER:-git}@${T_HOST}:22/<owner>/<repo>.git"
            fi
        done
    else
        log_info "Fallback ports (${alt_ports[*]}) on ${T_HOST} are also closed/filtered."
    fi

    if [[ "$T_HOST" == "github.com" && "$primary_port" == "22" ]] && probe_tcp_socket "ssh.github.com" "443" "false" >/dev/null; then
        log_pass "Alternative GitHub SSH endpoint ssh.github.com:443 IS reachable!"
        add_proposed_fix "Add to ~/.ssh/config: Host github.com -> Hostname ssh.github.com, Port 443, User git"
    fi

    if [[ "$ST_TCP" == "TIMEOUT" ]]; then
        if command_exists traceroute; then
            log_info "Short hop trace (max 8 hops) to ${T_RESOLVED_IP}:"
            traceroute -n -m 8 -w 2 "$T_RESOLVED_IP" 2>/dev/null | head -n 10 | sed 's/^/        /' || true
        elif command_exists tracepath; then
            log_info "Short path trace (max 8 hops) to ${T_RESOLVED_IP}:"
            tracepath -n -m 8 "$T_RESOLVED_IP" 2>/dev/null | head -n 10 | sed 's/^/        /' || true
        fi
    fi
}

check_git_clone_layer() {
    if ! command_exists git; then
        ST_GIT="NO_CLIENT"
        log_warn "Git client not installed."
        return 1
    fi

    local test_url="$T_RAW"
    if [[ "$T_PROTO" == "ssh" && "$T_PORT" != "22" && "$T_RAW" != ssh://* && -n "$T_PATH" ]]; then
        # Warn about SCP syntax vs ssh:// syntax for custom ports!
        local fixed_url="ssh://${T_USER:-git}@${T_HOST}:${T_PORT}/${T_PATH}"
        log_warn "Custom SSH port (${T_PORT}) requires 'ssh://' URL syntax for 'git clone'."
        add_proposed_fix "Clone using explicit ssh:// URL: git clone ${fixed_url}"
        test_url="$fixed_url"
    elif [[ "$T_PROTO" == "hostport" ]]; then
        test_url="ssh://git@${T_HOST}:${T_PORT}/"
        log_info "To clone from a custom SSH port, use: git clone ssh://git@${T_HOST}:${T_PORT}/<owner>/<repo>.git"
        add_proposed_fix "Use 'git clone ssh://git@${T_HOST}:${T_PORT}/<owner>/<repo>.git' (or HTTPS if port ${T_PORT} is HTTPS)."
        ST_GIT="INFO"
        return 0
    fi

    local ls_out ls_rc=0
    if command_exists timeout; then
        ls_out="$(GIT_TERMINAL_PROMPT=0 timeout "$((PROBE_TIMEOUT + 3))" git ls-remote --heads "$test_url" 2>&1)" || ls_rc=$?
    else
        ls_out="$(GIT_TERMINAL_PROMPT=0 git ls-remote --heads "$test_url" 2>&1)" || ls_rc=$?
    fi

    if [[ $ls_rc -eq 0 ]]; then
        ST_GIT="OK"
        log_pass "Git remote handshake ('git ls-remote') SUCCEEDED for ${test_url}!"
        return 0
    fi

    ST_GIT="FAIL"
    log_fail "Git ls-remote failed (exit ${ls_rc}): $(printf "%s" "$ls_out" | head -n 2 | tr '\n' ' ')"
    if echo "$ls_out" | grep -qiE "Could not resolve hostname|port .* invalid"; then
        add_root_cause "Git could not parse or resolve '${test_url}'."
        add_proposed_fix "For custom SSH ports, use 'ssh://git@${T_HOST}:${T_PORT}/owner/repo.git' instead of 'git@${T_HOST}:${T_PORT}:owner/repo.git'."
    elif echo "$ls_out" | grep -qiE "Permission denied|Authentication failed|401|403"; then
        add_root_cause "Git authentication failed for ${test_url}."
        add_proposed_fix "Verify SSH key ('ssh-add -l') or HTTPS Personal Access Token / credential helper."
    fi
    return 1
}

# ------------------------------------------------------------------------------
# Target Orchestrator & Reporting
# ------------------------------------------------------------------------------
diagnose_target() {
    local raw="$1"
    parse_target "$raw"

    ST_DNS="UNTESTED" ST_ROUTE="UNTESTED" ST_TCP="UNTESTED"
    ST_HTTP="UNTESTED" ST_HTTPS="UNTESTED" ST_SSH="UNTESTED" ST_GIT="UNTESTED"

    section "Target: ${T_RAW}"
    if [[ -z "$T_HOST" ]]; then
        log_fail "Could not parse hostname from '${T_RAW}'."
        MATRIX_ROWS+=("${T_RAW}"$'\x1f'"-"$'\x1f'"PARSE_ERR"$'\x1f'"-"$'\x1f'"-"$'\x1f'"-"$'\x1f'"-"$'\x1f'"-")
        return 1
    fi
    log_info "Parsed: proto=${T_PROTO}, host=${T_HOST}${T_PORT:+, port=$T_PORT}${T_PATH:+, path=$T_PATH}"

    if ! check_dns_layer; then
        MATRIX_ROWS+=("${T_RAW}"$'\x1f'"unresolved"$'\x1f'"FAIL"$'\x1f'"SKIP"$'\x1f'"SKIP"$'\x1f'"SKIP"$'\x1f'"SKIP"$'\x1f'"SKIP")
        return 1
    fi

    if ! check_routing_layer; then
        MATRIX_ROWS+=("${T_RAW}"$'\x1f'"${T_RESOLVED_IP}"$'\x1f'"OK"$'\x1f'"FAIL"$'\x1f'"SKIP"$'\x1f'"SKIP"$'\x1f'"SKIP"$'\x1f'"SKIP")
        return 1
    fi

    local tcp_port="${T_PORT:-22}"
    # Always verify TCP port reachability as a prerequisite for higher-level protocols
    check_tcp_telnet_layer "$tcp_port" || true
    if [[ "$ST_TCP" != "OK" ]]; then
        probe_fallback_ports "$tcp_port"
    fi

    should_test_proto "http"  && check_http_or_https_layer "http" "${T_PORT:-80}" || true
    should_test_proto "https" && check_http_or_https_layer "https" "$([[ "$T_PROTO" == "https" && -n "$T_PORT" ]] && echo "$T_PORT" || echo 443)" || true
    should_test_proto "ssh"   && check_ssh_layer "$([[ "$T_PROTO" == "ssh" || "$T_PROTO" == "hostport" ]] && echo "${T_PORT:-22}" || echo 22)" || true
    should_test_proto "git"   && check_git_clone_layer || true

    MATRIX_ROWS+=("${T_RAW}"$'\x1f'"${T_RESOLVED_IP}"$'\x1f'"${ST_DNS}"$'\x1f'"${ST_TCP}"$'\x1f'"${ST_HTTP}"$'\x1f'"${ST_HTTPS}"$'\x1f'"${ST_SSH}"$'\x1f'"${ST_GIT}")
}

print_text_summary() {
    section "Connectivity Summary Matrix"
    printf "  %-28s %-16s %-6s %-9s %-8s %-8s %-10s %-8s\n" \
        "TARGET" "RESOLVED IP" "DNS" "TCP" "HTTP" "HTTPS" "SSH" "GIT"
    printf "  %-28s %-16s %-6s %-9s %-8s %-8s %-10s %-8s\n" \
        "----------------------------" "----------------" "------" "---------" "--------" "--------" "----------" "--------"

    local row t ip dns tcp http https ssh_s git_s
    for row in "${MATRIX_ROWS[@]}"; do
        IFS=$'\x1f' read -r t ip dns tcp http https ssh_s git_s <<< "$row"
        (( ${#t} > 26 )) && t="${t:0:23}..."
        printf "  %-28s %-16s %-6s %-9s %-8s %-8s %-10s %-8s\n" \
            "$t" "$ip" "$dns" "$tcp" "$http" "$https" "$ssh_s" "$git_s"
    done

    if (( ${#ROOT_CAUSES[@]} > 0 )); then
        section "Root Causes Identified"
        local rc
        for rc in "${ROOT_CAUSES[@]}"; do
            echo "  ${C_RED}*${C_RESET} ${rc}"
        done
    fi

    if (( ${#PROPOSED_FIXES[@]} > 0 )); then
        section "Proposed Fixes"
        local fx
        for fx in "${PROPOSED_FIXES[@]}"; do
            log_fix "$fx"
        done
    fi
}

print_json_summary() {
    printf "{\n"
    printf "  \"version\": \"%s\",\n" "$(json_escape "$SCRIPT_VERSION")"
    printf "  \"results\": [\n"
    local idx=0 row t ip dns tcp http https ssh_s git_s
    for row in "${MATRIX_ROWS[@]}"; do
        IFS=$'\x1f' read -r t ip dns tcp http https ssh_s git_s <<< "$row"
        (( idx > 0 )) && printf ",\n"
        printf "    {\"target\": \"%s\", \"resolved_ip\": \"%s\", \"dns\": \"%s\", \"tcp\": \"%s\", \"http\": \"%s\", \"https\": \"%s\", \"ssh\": \"%s\", \"git\": \"%s\"}" \
            "$(json_escape "$t")" "$(json_escape "$ip")" "$(json_escape "$dns")" \
            "$(json_escape "$tcp")" "$(json_escape "$http")" "$(json_escape "$https")" \
            "$(json_escape "$ssh_s")" "$(json_escape "$git_s")"
        ((idx++))
    done
    printf "\n  ],\n"

    printf "  \"root_causes\": ["
    idx=0
    local item
    for item in "${ROOT_CAUSES[@]+"${ROOT_CAUSES[@]}"}"; do
        (( idx > 0 )) && printf ", "
        printf "\"%s\"" "$(json_escape "$item")"
        ((idx++))
    done
    printf "],\n"

    printf "  \"proposed_fixes\": ["
    idx=0
    for item in "${PROPOSED_FIXES[@]+"${PROPOSED_FIXES[@]}"}"; do
        (( idx > 0 )) && printf ", "
        printf "\"%s\"" "$(json_escape "$item")"
        ((idx++))
    done
    printf "]\n}\n"
}

interactive_prompt_targets() {
    echo ""
    echo "${C_CYAN}${C_BOLD}Connectivity Doctor v${SCRIPT_VERSION} - Multi-Protocol Diagnostic Wizard${C_RESET}"
    echo "Enter one or more targets separated by commas or spaces."
    echo "Examples: github.com, git.example.com:2222, ssh://git@host:2222/org/repo.git, https://host/repo.git"
    echo ""
    local input=""
    while [[ -z "$input" ]]; do
        read -r -p "Target(s): " input
    done
    add_targets_from_string "$input"

    local p_input=""
    read -r -p "Protocols to test [auto / all / tcp,http,https,ssh,git] (default: auto): " p_input
    [[ -n "$p_input" ]] && PROTOCOLS_REQ="$p_input"
}

main() {
    parse_args "$@"
    setup_colors

    if (( ${#TARGETS[@]} == 0 )); then
        if [[ "$NON_INTERACTIVE" == true ]]; then
            echo "Error: --targets or --host is required in --non-interactive mode." >&2
            exit 1
        fi
        interactive_prompt_targets
    fi

    local t
    for t in "${TARGETS[@]}"; do
        diagnose_target "$t" || true
    done

    if [[ "$OUTPUT_JSON" == true ]]; then
        print_json_summary
    else
        print_text_summary
    fi
}

main "$@"
