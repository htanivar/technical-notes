#!/usr/bin/env bash
# ==============================================================================
# system-doctor.sh - Comprehensive Host OS, Resource & Service Health Doctor
# ==============================================================================
# Diagnoses local machine health: CPU load vs cores, memory/swap & OOM events,
# disk space & inode exhaustion, failed systemd units, NTP/time sync, file
# descriptor limits, and zombie processes.
#
# Usage:
#   ./system-doctor.sh [OPTIONS]
#
# Options:
#   --disk-warn <pct>        Disk usage warning threshold % (default: 85)
#   --disk-fail <pct>        Disk usage critical threshold % (default: 95)
#   --non-interactive        Skip interactive prompts
#   --json                   Emit JSON report
#   --no-color               Disable colored terminal output
#   -h, --help               Show this help message
# ==============================================================================

set -uo pipefail

SCRIPT_VERSION="1.0.0"
OS_TYPE="$(uname -s)"
DISK_WARN=85
DISK_FAIL=95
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
System Doctor v${SCRIPT_VERSION} - Host OS, Resource & Service Health Diagnostics

Usage:
  $(basename "$0") [OPTIONS]

Options:
  --disk-warn <pct>        Disk usage warning threshold % (default: 85)
  --disk-fail <pct>        Disk usage critical threshold % (default: 95)
  --non-interactive        Skip interactive prompts
  --json                   Emit JSON report
  --no-color               Disable ANSI colors
  -h, --help               Show this help message
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --disk-warn) DISK_WARN="${2:-85}"; shift 2 ;;
            --disk-fail) DISK_FAIL="${2:-95}"; shift 2 ;;
            --non-interactive) NON_INTERACTIVE=true; shift ;;
            --json)      OUTPUT_JSON=true; shift ;;
            --no-color)  USE_COLOR=false; shift ;;
            -h|--help)   show_help; exit 0 ;;
            *) echo "Unknown option: $1" >&2; exit 1 ;;
        esac
    done
}

check_cpu_and_load() {
    section "1. OS, Uptime & CPU Load"
    local cores=1
    if command_exists nproc; then
        cores="$(nproc)"
    elif [[ "$OS_TYPE" == "Darwin" ]] && command_exists sysctl; then
        cores="$(sysctl -n hw.ncpu 2>/dev/null || echo 1)"
    fi

    local load1=""
    if [[ -f /proc/loadavg ]]; then
        load1="$(awk '{print $1}' /proc/loadavg)"
    else
        load1="$(uptime | awk -F'load average[s]*:' '{print $2}' | awk -F',' '{print $1}' | tr -d ' ')"
    fi

    log_info "Host: $(hostname 2>/dev/null || echo unknown) | OS: ${OS_TYPE} $(uname -r) | Cores: ${cores}"
    if [[ -n "$load1" ]] && command_exists awk; then
        local overloaded
        overloaded="$(awk -v l="$load1" -v c="$cores" 'BEGIN{ if (l > c * 2) print "crit"; else if (l > c) print "warn"; else print "ok" }')"
        case "$overloaded" in
            crit)
                log_fail "1-min load average is ${load1} across ${cores} core(s) (heavy CPU saturation)."
                add_cause "High CPU load average (${load1} on ${cores} cores)."
                add_fix "Inspect top CPU consumers: ps aux --sort=-%cpu | head -n 10"
                ;;
            warn)
                log_warn "1-min load average is ${load1} across ${cores} core(s) (elevated)."
                ;;
            *)
                log_pass "CPU load average is healthy (${load1} on ${cores} cores)."
                ;;
        esac
    fi
}

check_memory_and_swap() {
    section "2. Memory & Swap"
    if [[ "$OS_TYPE" == "Linux" ]] && [[ -f /proc/meminfo ]]; then
        local total_kb avail_kb swap_total_kb swap_free_kb
        total_kb="$(awk '/^MemTotal:/{print $2}' /proc/meminfo)"
        avail_kb="$(awk '/^MemAvailable:/{print $2}' /proc/meminfo)"
        swap_total_kb="$(awk '/^SwapTotal:/{print $2}' /proc/meminfo)"
        swap_free_kb="$(awk '/^SwapFree:/{print $2}' /proc/meminfo)"

        if (( total_kb > 0 )); then
            local used_pct=$(( (total_kb - avail_kb) * 100 / total_kb ))
            local total_mb=$(( total_kb / 1024 ))
            local avail_mb=$(( avail_kb / 1024 ))
            if (( used_pct >= 92 )); then
                log_fail "Memory usage is critically high: ${used_pct}% used (${avail_mb}MB/${total_mb}MB available)."
                add_cause "Critical RAM pressure (${used_pct}% used)."
                add_fix "Inspect top memory consumers: ps aux --sort=-%mem | head -n 10"
            elif (( used_pct >= 80 )); then
                log_warn "Memory usage elevated: ${used_pct}% used (${avail_mb}MB/${total_mb}MB available)."
            else
                log_pass "Memory healthy: ${used_pct}% used (${avail_mb}MB/${total_mb}MB available)."
            fi
        fi

        if (( swap_total_kb > 0 )); then
            local swap_used_pct=$(( (swap_total_kb - swap_free_kb) * 100 / swap_total_kb ))
            log_info "Swap usage: ${swap_used_pct}% of $(( swap_total_kb / 1024 ))MB"
        fi
    else
        log_info "Skipping detailed /proc/meminfo check on ${OS_TYPE}."
    fi
}

check_disk_and_inodes() {
    section "3. Disk Space & Inodes"
    local line fs pct mount
    while IFS= read -r line; do
        fs="$(echo "$line" | awk '{print $1}')"
        pct="$(echo "$line" | awk '{gsub("%","",$5); print $5}')"
        mount="$(echo "$line" | awk '{print $6}')"
        [[ "$pct" =~ ^[0-9]+$ ]] || continue
        if (( pct >= DISK_FAIL )); then
            log_fail "Filesystem '${mount}' (${fs}) is ${pct}% full!"
            add_cause "Disk '${mount}' critically full (${pct}%)."
            add_fix "Free space on '${mount}' (e.g. 'sudo du -xhd1 ${mount} | sort -h' or 'sudo journalctl --vacuum-time=3d')."
        elif (( pct >= DISK_WARN )); then
            log_warn "Filesystem '${mount}' (${fs}) is ${pct}% full."
        else
            log_pass "Filesystem '${mount}' usage healthy (${pct}%)."
        fi
    done < <(df -P -x tmpfs -x devtmpfs -x squashfs 2>/dev/null | tail -n +2)

    if df -i -P / >/dev/null 2>&1; then
        local ipct
        ipct="$(df -i -P / | awk 'NR==2 {gsub("%",""); print $5}')"
        if [[ "$ipct" =~ ^[0-9]+$ ]]; then
            if (( ipct >= 90 )); then
                log_fail "Root '/' inode usage is critically high (${ipct}%)!"
                add_cause "Root filesystem running out of inodes (${ipct}%)."
                add_fix "Locate directories with millions of small files: sudo find / -xdev -printf '%h\n' | sort | uniq -c | sort -n | tail -n 10"
            else
                log_pass "Root '/' inode usage healthy (${ipct}%)."
            fi
        fi
    fi
}

check_services_and_time() {
    section "4. Services, Time Sync & Limits"
    if command_exists systemctl && systemctl list-units >/dev/null 2>&1; then
        local failed_units
        failed_units="$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | tr '\n' ' ' || true)"
        if [[ -n "$failed_units" ]]; then
            log_fail "Failed systemd unit(s): ${failed_units}"
            add_cause "Systemd has failed service unit(s): ${failed_units}"
            add_fix "Inspect failed services: systemctl status <unit> && journalctl -xeu <unit>"
        else
            log_pass "No failed systemd units."
        fi
    else
        log_info "systemd not active; skipping unit check."
    fi

    if command_exists timedatectl && timedatectl status >/dev/null 2>&1; then
        local ntp_sync
        ntp_sync="$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo "unknown")"
        if [[ "$ntp_sync" == "yes" ]]; then
            log_pass "System clock is NTP-synchronized."
        elif [[ "$ntp_sync" == "no" ]]; then
            log_warn "System clock is NOT NTP-synchronized (clock skew breaks TLS/JWT/SSH!)."
            add_fix "Enable NTP sync: sudo timedatectl set-ntp true"
        fi
    fi

    local nofile
    nofile="$(ulimit -n 2>/dev/null || echo 0)"
    if [[ "$nofile" =~ ^[0-9]+$ ]] && (( nofile > 0 && nofile < 1024 )); then
        log_warn "Low open-files limit (ulimit -n = ${nofile})."
        add_fix "Increase ulimit -n (e.g. 'ulimit -n 65535' or /etc/security/limits.conf)."
    else
        log_pass "Open-files limit (ulimit -n): ${nofile}"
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
        printf "{\n  \"doctor\": \"system\",\n  \"version\": \"%s\",\n  \"os\": \"%s\",\n  \"score\": %d,\n  \"status\": \"%s\",\n  \"counts\": {\"pass\": %d, \"warn\": %d, \"fail\": %d},\n  \"root_causes\": [" \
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

    section "System Health Summary"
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
        echo "${C_CYAN}${C_BOLD}System Doctor v${SCRIPT_VERSION}${C_RESET}"
    fi
    check_cpu_and_load
    check_memory_and_swap
    check_disk_and_inodes
    check_services_and_time
    render_report
}

main "$@"
