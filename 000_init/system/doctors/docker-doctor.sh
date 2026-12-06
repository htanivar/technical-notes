#!/usr/bin/env bash
# ==============================================================================
# docker-doctor.sh - Comprehensive Interactive Docker Diagnostic & Fix Tool
# ==============================================================================
# Designed for VPS and local environments to diagnose Docker installation,
# daemon health, permissions, configuration, disk/space usage, images,
# containers, and common weaknesses — with interactive, user-approved fixes
# and full command execution logging.
#
# Usage:
#   ./docker-doctor.sh [OPTIONS]
#
# Options:
#   --dry-run            Show issues, root causes, and proposed fix commands
#                        without executing any system changes
#   --non-interactive    Skip all interactive prompts (automated health report)
#   --no-color           Disable colored terminal output
#   --report <file>      Save health report to <file> (.txt, .md, or .json)
#   --format <fmt>       Report format: text, md, or json (default: auto/text)
#   --log <file>         Write executed fix commands & outputs to <file>
#   -h, --help           Show this help message
#   -v, --version        Show script version
# ==============================================================================

set -u

# ------------------------------------------------------------------------------
# Global State & Defaults
# ------------------------------------------------------------------------------
SCRIPT_VERSION="1.0.0"
DRY_RUN=false
NON_INTERACTIVE=false
USE_COLOR=true
REPORT_FILE=""
REPORT_FORMAT=""         # "text", "md", or "json"
ACTION_LOG_FILE=""

OS_TYPE="$(uname -s)"
HOST_NAME="$(hostname 2>/dev/null || echo unknown)"
CURRENT_USER="$(id -un 2>/dev/null || whoami 2>/dev/null || echo unknown)"
BACKUP_SUFFIX=".bak.$(date +%Y%m%d_%H%M%S)"
TEMP_DIR=""
REPORT_TIMESTAMP="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

# Discovered Docker Facts
DOCKER_BIN=""
DOCKER_INSTALLED=false
DOCKER_CLIENT_VER=""
DOCKER_SERVER_VER=""
DOCKER_API_VER=""
COMPOSE_CMD=""
COMPOSE_VER=""
BUILDX_VER=""
DOCKER_DAEMON_RUNNING=false
DOCKER_ACCESSIBLE=false
DOCKER_ROOTLESS=false
DOCKER_ROOT_DIR="/var/lib/docker"
DOCKER_STORAGE_DRIVER=""
DOCKER_LOGGING_DRIVER=""
DOCKER_CONTEXT=""
DOCKER_SOCKET="/var/run/docker.sock"
SUDO_PREFIX=""

# Inventory Metrics
IMG_TOTAL=0
IMG_DANGLING=0
CNT_TOTAL=0
CNT_RUNNING=0
CNT_STOPPED=0
CNT_UNHEALTHY=0
CNT_RESTARTING=0
VOL_TOTAL=0
VOL_DANGLING=0
NET_TOTAL=0
DISK_USE_PCT=""

# Tracking arrays for Report & Audit
CURRENT_SECTION="General"
HEALTH_SCORE=100
HEALTH_STATUS="HEALTHY"
declare -a HEALTH_CHECKS=()
declare -a FINDINGS_PASS=()
declare -a FINDINGS_WARN=()
declare -a FINDINGS_FAIL=()
declare -a ROOT_CAUSES=()
declare -a SUGGESTED_SOLUTIONS=()
declare -a COMMANDS_EXECUTED=()
declare -a FIXES_APPLIED=()
declare -a MANUAL_STEPS=()

# Colors (initialized by setup_colors)
C_RESET=""
C_BOLD=""
C_DIM=""
C_RED=""
C_GREEN=""
C_YELLOW=""
C_BLUE=""
C_CYAN=""
C_MAGENTA=""

# ------------------------------------------------------------------------------
# Cleanup & Signal Handling
# ------------------------------------------------------------------------------
cleanup() {
    if [[ -n "$TEMP_DIR" && -d "$TEMP_DIR" ]]; then
        rm -rf "$TEMP_DIR"
    fi
}
trap cleanup EXIT
trap 'printf "\n" >&2; exit 130' INT TERM

# ------------------------------------------------------------------------------
# UI, Logging & Audit Helpers
# ------------------------------------------------------------------------------
setup_colors() {
    if [[ "$USE_COLOR" == true && -t 1 ]]; then
        C_RESET=$'\033[0m'
        C_BOLD=$'\033[1m'
        C_DIM=$'\033[2m'
        C_RED=$'\033[0;31m'
        C_GREEN=$'\033[0;32m'
        C_YELLOW=$'\033[0;33m'
        C_BLUE=$'\033[0;34m'
        C_CYAN=$'\033[0;36m'
        C_MAGENTA=$'\033[0;35m'
    fi
}

print_banner() {
    echo ""
    echo "${C_CYAN}${C_BOLD}======================================================================${C_RESET}"
    echo "${C_CYAN}${C_BOLD}   Docker Doctor v${SCRIPT_VERSION} - Interactive Docker Diagnostic & Fix Tool${C_RESET}"
    echo "${C_CYAN}${C_BOLD}======================================================================${C_RESET}"
    echo "   Host: ${HOST_NAME} | User: ${CURRENT_USER} | OS: ${OS_TYPE}"
    if [[ "$DRY_RUN" == true ]]; then
        echo "${C_YELLOW}${C_BOLD}   [DRY-RUN MODE] No files or system settings will be modified.${C_RESET}"
    fi
    if [[ -n "$ACTION_LOG_FILE" ]]; then
        echo "   Action Log: ${ACTION_LOG_FILE}"
    fi
    echo ""
}

section_header() {
    local title="$1"
    CURRENT_SECTION="$title"
    echo ""
    echo "${C_BLUE}${C_BOLD}--- ${title} ---${C_RESET}"
}

record_check() {
    local status="$1"
    local message="$2"
    local clean_msg="${message//$'\n'/ }"
    HEALTH_CHECKS+=("${CURRENT_SECTION}"$'\x1f'"${status}"$'\x1f'"${clean_msg}")
}

log_info() {
    echo "${C_CYAN}[INFO]${C_RESET} $1"
}

log_pass() {
    echo "${C_GREEN}[PASS]${C_RESET} $1"
    FINDINGS_PASS+=("$1")
    record_check "PASS" "$1"
}

log_warn() {
    echo "${C_YELLOW}[WARN]${C_RESET} $1"
    FINDINGS_WARN+=("$1")
    record_check "WARN" "$1"
}

log_fail() {
    echo "${C_RED}[FAIL]${C_RESET} $1"
    FINDINGS_FAIL+=("$1")
    record_check "FAIL" "$1"
}

log_issue_detail() {
    local issue="$1"
    local root_cause="$2"
    local solution="$3"
    echo "       ${C_RED}Issue:${C_RESET}     $issue"
    echo "       ${C_DIM}Root Cause:${C_RESET} $root_cause"
    echo "       ${C_CYAN}Solution:${C_RESET}   $solution"
    add_unique_item ROOT_CAUSES "${issue} -> ${root_cause}"
    add_unique_item SUGGESTED_SOLUTIONS "$solution"
}

log_fix() {
    echo "${C_MAGENTA}[FIX]${C_RESET}  $1"
}

add_unique_item() {
    local -n arr_ref=$1
    local val="$2"
    local existing
    for existing in "${arr_ref[@]+"${arr_ref[@]}"}"; do
        if [[ "$existing" == "$val" ]]; then
            return 0
        fi
    done
    arr_ref+=("$val")
}

add_manual_step() {
    add_unique_item MANUAL_STEPS "$1"
}

append_action_log() {
    local line="$1"
    if [[ -n "$ACTION_LOG_FILE" ]]; then
        mkdir -p "$(dirname "$ACTION_LOG_FILE")" 2>/dev/null || true
        printf "[%s] %s\n" "$(date -u +"%Y-%m-%dT%H:%M:%SZ")" "$line" >> "$ACTION_LOG_FILE"
    fi
}

# Prompt user for yes/no. Default is N unless second arg is "Y".
ask_yes_no() {
    local prompt="$1"
    local default="${2:-N}"
    if [[ "$NON_INTERACTIVE" == true ]]; then
        return 1
    fi
    local reply=""
    local hint="[y/N]"
    if [[ "$default" == "Y" || "$default" == "y" ]]; then
        hint="[Y/n]"
    fi
    read -r -p "${C_YELLOW}[?]${C_RESET} ${prompt} ${hint}: " reply || return 1
    reply="${reply:-$default}"
    [[ "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]
}

ask_input() {
    local prompt="$1"
    local default="${2:-}"
    local reply=""
    if [[ -n "$default" ]]; then
        read -r -p "${C_YELLOW}[?]${C_RESET} ${prompt} [${default}]: " reply || true
        printf '%s' "${reply:-$default}"
    else
        read -r -p "${C_YELLOW}[?]${C_RESET} ${prompt}: " reply || true
        printf '%s' "$reply"
    fi
}

have() {
    command -v "$1" >/dev/null 2>&1
}

init_sudo_prefix() {
    if [[ "$(id -u)" -eq 0 ]]; then
        SUDO_PREFIX=""
    elif have sudo; then
        SUDO_PREFIX="sudo"
    else
        SUDO_PREFIX=""
    fi
}

# Execute a fix command transparently, logging command, issue, and result.
# Usage: run_logged_fix "Description of fix" "cmd arg1 arg2"
run_logged_fix() {
    local desc="$1"
    local cmd_str="$2"

    log_fix "Proposed command: ${C_BOLD}${cmd_str}${C_RESET}"
    if [[ "$DRY_RUN" == true ]]; then
        log_info "[DRY-RUN] Skipped executing: $cmd_str"
        append_action_log "DRY-RUN | $desc | CMD: $cmd_str"
        return 0
    fi

    if ! ask_yes_no "Execute this fix now (${desc})?" "N"; then
        log_info "Skipped by user."
        append_action_log "SKIPPED | $desc | CMD: $cmd_str"
        add_manual_step "Run manually: $cmd_str ($desc)"
        return 1
    fi

    COMMANDS_EXECUTED+=("$cmd_str")
    append_action_log "EXEC | $desc | CMD: $cmd_str"

    local output rc
    output=$(bash -c "$cmd_str" 2>&1)
    rc=$?

    if [[ -n "$output" ]]; then
        echo "$output" | sed 's/^/       /'
        append_action_log "OUTPUT (rc=$rc): ${output//$'\n'/ | }"
    fi

    if [[ $rc -eq 0 ]]; then
        log_pass "Applied fix: $desc"
        FIXES_APPLIED+=("${desc} (cmd: ${cmd_str})")
        return 0
    else
        log_fail "Fix command failed (exit $rc): $cmd_str"
        add_manual_step "Fix failed — inspect output and run manually: $cmd_str"
        return 1
    fi
}

# Run docker command with sudo fallback if needed during read-only diagnostics
docker_cmd() {
    if [[ "$DOCKER_ACCESSIBLE" == true ]]; then
        docker "$@"
    elif [[ -n "$SUDO_PREFIX" ]] && $SUDO_PREFIX -n docker info >/dev/null 2>&1; then
        $SUDO_PREFIX docker "$@"
    else
        docker "$@"
    fi
}

# ------------------------------------------------------------------------------
# CLI Argument Parsing
# ------------------------------------------------------------------------------
show_help() {
    cat <<EOF
Docker Doctor v${SCRIPT_VERSION} - Interactive Docker Diagnostic & Fix Tool

Usage:
  $(basename "$0") [OPTIONS]

Options:
  --dry-run            Show issues, root causes, and fix commands without modifying system
  --non-interactive    Run all checks without interactive prompts (for CI/health reports)
  --no-color           Disable colored terminal output
  --report <file>      Save health report to <file> (.txt, .md, or .json)
  --format <fmt>       Report format: text, md, or json (default: auto/text)
  --log <file>         Log all executed fix commands and outputs to <file>
  -h, --help           Show this help message
  -v, --version        Show version

Examples:
  $(basename "$0")
  $(basename "$0") --dry-run
  $(basename "$0") --non-interactive --report ./docker-health.md
  $(basename "$0") --log ./docker-fixes.log
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run)
                DRY_RUN=true
                shift
                ;;
            --non-interactive)
                NON_INTERACTIVE=true
                shift
                ;;
            --no-color)
                USE_COLOR=false
                shift
                ;;
            --report)
                [[ $# -lt 2 ]] && { echo "Error: --report requires a file path." >&2; exit 2; }
                REPORT_FILE="$2"
                shift 2
                ;;
            --format)
                [[ $# -lt 2 ]] && { echo "Error: --format requires text, md, or json." >&2; exit 2; }
                REPORT_FORMAT="$2"
                shift 2
                ;;
            --log)
                [[ $# -lt 2 ]] && { echo "Error: --log requires a file path." >&2; exit 2; }
                ACTION_LOG_FILE="$2"
                shift 2
                ;;
            -h|--help)
                show_help
                exit 0
                ;;
            -v|--version)
                echo "docker-doctor.sh v${SCRIPT_VERSION}"
                exit 0
                ;;
            *)
                echo "Unknown option: $1" >&2
                show_help >&2
                exit 2
                ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# Check 1: Docker Installation & Versions
# ------------------------------------------------------------------------------
check_docker_installation() {
    section_header "1. Docker Installation & Versions"

    if have docker; then
        DOCKER_BIN="$(command -v docker)"
        DOCKER_INSTALLED=true
        DOCKER_CLIENT_VER="$(docker --version 2>/dev/null || echo 'unknown')"
        log_pass "Docker CLI installed at ${DOCKER_BIN} (${DOCKER_CLIENT_VER})"
    else
        DOCKER_INSTALLED=false
        log_fail "Docker CLI ('docker') is not installed or not in PATH."
        log_issue_detail \
            "Docker binary not found in PATH ($PATH)" \
            "Docker Engine/CLI has not been installed on this host, or PATH is missing its directory." \
            "Install Docker Engine using the official convenience script (curl -fsSL https://get.docker.com | sh) or your OS package manager."

        if [[ "$OS_TYPE" == "Linux" ]]; then
            local install_cmd="curl -fsSL https://get.docker.com | ${SUDO_PREFIX:+$SUDO_PREFIX }sh"
            if have curl; then
                run_logged_fix "Install Docker via get.docker.com" "$install_cmd" || true
                if have docker; then
                    DOCKER_INSTALLED=true
                    DOCKER_BIN="$(command -v docker)"
                    DOCKER_CLIENT_VER="$(docker --version 2>/dev/null || echo 'unknown')"
                fi
            else
                add_manual_step "Install curl and Docker: sudo apt-get update && sudo apt-get install -y curl && curl -fsSL https://get.docker.com | sudo sh"
            fi
        else
            add_manual_step "Install Docker Desktop for ${OS_TYPE}: https://docs.docker.com/get-docker/"
        fi
    fi

    [[ "$DOCKER_INSTALLED" == true ]] || return 0

    # Check Docker Compose (v2 plugin or v1 standalone)
    if docker compose version >/dev/null 2>&1; then
        COMPOSE_CMD="docker compose"
        COMPOSE_VER="$(docker compose version 2>/dev/null)"
        log_pass "Docker Compose v2 available: ${COMPOSE_VER}"
    elif have docker-compose; then
        COMPOSE_CMD="docker-compose"
        COMPOSE_VER="$(docker-compose --version 2>/dev/null)"
        log_warn "Legacy Docker Compose v1 found (${COMPOSE_VER}); v2 plugin ('docker compose') is recommended."
        log_issue_detail \
            "Docker Compose v2 plugin not installed" \
            "Only legacy docker-compose v1 is present; modern compose files prefer 'docker compose'." \
            "Install docker-compose-plugin via package manager."
        if have apt-get; then
            run_logged_fix "Install docker-compose-plugin" "${SUDO_PREFIX:+$SUDO_PREFIX }apt-get update && ${SUDO_PREFIX:+$SUDO_PREFIX }apt-get install -y docker-compose-plugin" || true
        fi
    else
        log_warn "Docker Compose is not installed."
        log_issue_detail \
            "Neither 'docker compose' (v2) nor 'docker-compose' (v1) found" \
            "docker-compose-plugin package is missing." \
            "Install docker-compose-plugin (e.g., sudo apt-get install -y docker-compose-plugin)."
        if have apt-get; then
            run_logged_fix "Install docker-compose-plugin" "${SUDO_PREFIX:+$SUDO_PREFIX }apt-get update && ${SUDO_PREFIX:+$SUDO_PREFIX }apt-get install -y docker-compose-plugin" || true
        elif have dnf; then
            run_logged_fix "Install docker-compose-plugin" "${SUDO_PREFIX:+$SUDO_PREFIX }dnf install -y docker-compose-plugin" || true
        else
            add_manual_step "Install Docker Compose v2 plugin: https://docs.docker.com/compose/install/"
        fi
    fi

    # Check Buildx
    if docker buildx version >/dev/null 2>&1; then
        BUILDX_VER="$(docker buildx version 2>/dev/null | head -n 1)"
        log_pass "Docker Buildx available: ${BUILDX_VER}"
    else
        log_warn "Docker Buildx plugin not available."
        add_manual_step "Install docker-buildx-plugin if you build multi-arch or BuildKit images."
    fi

    # Check Context
    DOCKER_CONTEXT="$(docker context show 2>/dev/null || echo 'default')"
    log_info "Active Docker context: ${DOCKER_CONTEXT}"
    if [[ -n "${DOCKER_HOST:-}" ]]; then
        log_info "DOCKER_HOST is set to: ${DOCKER_HOST}"
    fi
}

# ------------------------------------------------------------------------------
# Check 2: Daemon Status, Socket & User Permissions
# ------------------------------------------------------------------------------
check_daemon_and_permissions() {
    section_header "2. Daemon Health, Socket & Permissions"
    [[ "$DOCKER_INSTALLED" == true ]] || { log_warn "Skipping daemon checks (Docker CLI not installed)."; return 0; }

    # Detect rootless mode
    if [[ -n "${XDG_RUNTIME_DIR:-}" && -S "${XDG_RUNTIME_DIR}/docker.sock" ]]; then
        DOCKER_ROOTLESS=true
        DOCKER_SOCKET="${XDG_RUNTIME_DIR}/docker.sock"
        log_info "Detected rootless Docker socket: ${DOCKER_SOCKET}"
    fi

    # 1) Check systemd / service status on Linux
    if [[ "$OS_TYPE" == "Linux" ]] && have systemctl; then
        if systemctl is-active --quiet docker 2>/dev/null; then
            DOCKER_DAEMON_RUNNING=true
            log_pass "systemd service 'docker' is active (running)."
        elif systemctl is-active --quiet docker.service 2>/dev/null; then
            DOCKER_DAEMON_RUNNING=true
            log_pass "systemd service 'docker.service' is active (running)."
        else
            local svc_state
            svc_state="$(systemctl is-active docker 2>/dev/null || echo 'inactive')"
            if [[ "$DOCKER_ROOTLESS" == true ]] && systemctl --user is-active --quiet docker 2>/dev/null; then
                DOCKER_DAEMON_RUNNING=true
                log_pass "Rootless user systemd service 'docker' is active."
            else
                log_fail "Docker daemon service is not running (state: ${svc_state})."
                log_issue_detail \
                    "Docker daemon is stopped or failed to start" \
                    "The docker systemd service is '${svc_state}'. Without the daemon running, all container/image commands fail." \
                    "Start the daemon with 'sudo systemctl start docker' and inspect 'journalctl -u docker -n 50' if it fails."
                run_logged_fix "Start Docker daemon via systemd" "${SUDO_PREFIX:+$SUDO_PREFIX }systemctl start docker" || true
                if systemctl is-active --quiet docker 2>/dev/null; then
                    DOCKER_DAEMON_RUNNING=true
                else
                    log_info "Recent dockerd journal entries:"
                    ${SUDO_PREFIX:+$SUDO_PREFIX }journalctl -u docker -n 15 --no-pager 2>/dev/null | sed 's/^/       /' || true
                fi
            fi
        fi

        # Check enable-on-boot
        if systemctl is-enabled --quiet docker 2>/dev/null; then
            log_pass "Docker service is enabled to start on boot."
        else
            log_warn "Docker service is NOT enabled on boot."
            log_issue_detail \
                "Docker will not auto-start after a VPS reboot" \
                "systemd unit 'docker.service' is disabled." \
                "Run 'sudo systemctl enable docker' so containers/daemon survive reboots."
            run_logged_fix "Enable Docker service on boot" "${SUDO_PREFIX:+$SUDO_PREFIX }systemctl enable docker" || true
        fi
    fi

    # 2) Check Docker socket
    if [[ -S "$DOCKER_SOCKET" ]]; then
        local sock_perms
        sock_perms="$(stat -c '%a %U:%G' "$DOCKER_SOCKET" 2>/dev/null || stat -f '%Lp %Su:%Sg' "$DOCKER_SOCKET" 2>/dev/null || echo 'unknown')"
        log_pass "Docker socket exists at ${DOCKER_SOCKET} (${sock_perms})."
    elif [[ -n "${DOCKER_HOST:-}" ]]; then
        log_info "Using custom DOCKER_HOST=${DOCKER_HOST} (skipping local socket file check)."
    else
        log_fail "Docker socket not found at ${DOCKER_SOCKET}."
        log_issue_detail \
            "Missing ${DOCKER_SOCKET}" \
            "Docker daemon is not running or docker.socket unit is stopped." \
            "Start docker.socket / docker.service: sudo systemctl start docker.socket docker.service"
        if have systemctl; then
            run_logged_fix "Start docker.socket and docker.service" "${SUDO_PREFIX:+$SUDO_PREFIX }systemctl start docker.socket docker.service" || true
        fi
    fi

    # 3) Test non-sudo 'docker info'
    local info_err=""
    if info_err="$(docker info 2>&1 >/dev/null)"; then
        DOCKER_ACCESSIBLE=true
        DOCKER_DAEMON_RUNNING=true
        log_pass "Current user '${CURRENT_USER}' can communicate with Docker daemon without sudo."
    else
        DOCKER_ACCESSIBLE=false
        if echo "$info_err" | grep -qiE "permission denied|Got permission denied"; then
            log_fail "Permission denied accessing Docker daemon as user '${CURRENT_USER}'."
            local in_docker_group=false
            if id -nG "$CURRENT_USER" 2>/dev/null | tr ' ' '\n' | grep -qx "docker"; then
                in_docker_group=true
            fi

            if [[ "$in_docker_group" == true ]]; then
                log_issue_detail \
                    "User '${CURRENT_USER}' is in 'docker' group, but current shell session lacks the group token" \
                    "Group membership changes do not apply to already-open login sessions." \
                    "Run 'newgrp docker' or log out and SSH back in."
                add_manual_step "Refresh group membership in your shell: run 'newgrp docker' or reconnect SSH."
            else
                log_issue_detail \
                    "User '${CURRENT_USER}' is not in the 'docker' group" \
                    "${DOCKER_SOCKET} is owned by root:docker; non-root users without 'docker' group membership cannot run docker commands." \
                    "Add user to docker group: sudo usermod -aG docker ${CURRENT_USER} && newgrp docker"
                if [[ "$OS_TYPE" == "Linux" ]]; then
                    run_logged_fix "Add '${CURRENT_USER}' to 'docker' group" "${SUDO_PREFIX:+$SUDO_PREFIX }usermod -aG docker ${CURRENT_USER}" || true
                    add_manual_step "After adding '${CURRENT_USER}' to 'docker' group, run 'newgrp docker' or re-login for it to take effect."
                fi
            fi
        elif echo "$info_err" | grep -qiE "Cannot connect to the Docker daemon|Is the docker daemon running"; then
            log_fail "Cannot connect to the Docker daemon."
            log_issue_detail \
                "Docker CLI cannot reach daemon at ${DOCKER_HOST:-$DOCKER_SOCKET}" \
                "Daemon is stopped, crashed, or DOCKER_HOST points to an unreachable endpoint." \
                "Verify 'sudo systemctl status docker' or unset an invalid DOCKER_HOST."
            if [[ "$OS_TYPE" == "Linux" ]] && have service && ! have systemctl; then
                run_logged_fix "Start Docker service" "${SUDO_PREFIX:+$SUDO_PREFIX }service docker start" || true
            fi
        else
            log_fail "Docker daemon check failed: ${info_err//$'\n'/ }"
            log_issue_detail \
                "Unexpected error from 'docker info'" \
                "${info_err//$'\n'/ }" \
                "Check daemon logs: sudo journalctl -u docker -n 50"
        fi
    fi

    # Collect Server Version & Driver info if accessible (or via passwordless sudo)
    if [[ "$DOCKER_ACCESSIBLE" == true ]] || { [[ -n "$SUDO_PREFIX" ]] && $SUDO_PREFIX -n docker info >/dev/null 2>&1; }; then
        DOCKER_DAEMON_RUNNING=true
        DOCKER_SERVER_VER="$(docker_cmd version --format '{{.Server.Version}}' 2>/dev/null || echo 'unknown')"
        DOCKER_API_VER="$(docker_cmd version --format '{{.Server.APIVersion}}' 2>/dev/null || echo 'unknown')"
        DOCKER_ROOT_DIR="$(docker_cmd info --format '{{.DockerRootDir}}' 2>/dev/null || echo '/var/lib/docker')"
        DOCKER_STORAGE_DRIVER="$(docker_cmd info --format '{{.Driver}}' 2>/dev/null || echo 'unknown')"
        DOCKER_LOGGING_DRIVER="$(docker_cmd info --format '{{.LoggingDriver}}' 2>/dev/null || echo 'unknown')"
        log_info "Engine: v${DOCKER_SERVER_VER} | API: ${DOCKER_API_VER} | Storage: ${DOCKER_STORAGE_DRIVER} | Logging: ${DOCKER_LOGGING_DRIVER} | Root: ${DOCKER_ROOT_DIR}"
    fi
}

# ------------------------------------------------------------------------------
# Check 3: Configuration & Security Weaknesses
# ------------------------------------------------------------------------------
check_docker_config_and_security() {
    section_header "3. Daemon Configuration & Security"

    local daemon_json="/etc/docker/daemon.json"
    if [[ -f "$daemon_json" ]]; then
        log_info "Found ${daemon_json}"
        # Validate JSON syntax
        local json_ok=false
        if have python3; then
            if python3 -m json.tool "$daemon_json" >/dev/null 2>&1; then
                json_ok=true
            fi
        elif have jq; then
            if jq -e . "$daemon_json" >/dev/null 2>&1; then
                json_ok=true
            fi
        else
            json_ok=true
        fi

        if [[ "$json_ok" == true ]]; then
            log_pass "${daemon_json} is valid JSON."
        else
            log_fail "${daemon_json} contains invalid JSON syntax."
            log_issue_detail \
                "Malformed ${daemon_json}" \
                "Syntax errors in daemon.json prevent dockerd from starting or reloading." \
                "Back up ${daemon_json} and fix JSON syntax."
            add_manual_step "Validate and repair ${daemon_json} (e.g., python3 -m json.tool ${daemon_json})."
        fi

        # Check log rotation settings
        if grep -q '"max-size"' "$daemon_json" 2>/dev/null; then
            log_pass "Container log rotation ('max-size') is configured in ${daemon_json}."
        else
            log_warn "Container log rotation ('max-size') is NOT configured in ${daemon_json}."
            log_issue_detail \
                "Unbounded container JSON logs can exhaust VPS disk space" \
                "Docker defaults to unlimited json-file log size unless 'log-opts.max-size' is set." \
                "Configure 'log-driver': 'json-file' with 'max-size': '10m' and 'max-file': '3' in ${daemon_json}."
            add_manual_step "Add log rotation to ${daemon_json} (max-size: 10m, max-file: 3) and reload docker."
        fi
    else
        log_warn "${daemon_json} does not exist (using Docker defaults: unbounded container logs)."
        log_issue_detail \
            "No ${daemon_json} present; container logs have no size limit" \
            "Default Docker configuration does not rotate json-file logs, which commonly fills VPS disks over time." \
            "Create ${daemon_json} with log rotation (max-size: 10m, max-file: 3) and restart Docker."
        if [[ "$OS_TYPE" == "Linux" ]]; then
            local create_cfg_cmd="${SUDO_PREFIX:+$SUDO_PREFIX }mkdir -p /etc/docker && printf '{\n  \"log-driver\": \"json-file\",\n  \"log-opts\": {\n    \"max-size\": \"10m\",\n    \"max-file\": \"3\"\n  }\n}\n' | ${SUDO_PREFIX:+$SUDO_PREFIX }tee /etc/docker/daemon.json >/dev/null"
            if run_logged_fix "Create ${daemon_json} with log rotation (10m x 3)" "$create_cfg_cmd"; then
                if [[ "$DOCKER_DAEMON_RUNNING" == true ]] && have systemctl; then
                    run_logged_fix "Reload/Restart Docker to apply daemon.json" "${SUDO_PREFIX:+$SUDO_PREFIX }systemctl restart docker" || true
                fi
            fi
        fi
    fi

    # Check for insecure exposed TCP port 2375
    if ps aux 2>/dev/null | grep -E 'dockerd.*2375' | grep -vq grep; then
        log_fail "Docker daemon appears to be listening on unencrypted TCP port 2375!"
        log_issue_detail \
            "Unauthenticated Docker API exposed on port 2375" \
            "Anyone who can reach port 2375 gains root-equivalent control over the host." \
            "Remove '-H tcp://0.0.0.0:2375' from dockerd flags or enable TLS (port 2376)."
        add_manual_step "Disable unencrypted TCP 2375 in /etc/docker/daemon.json or systemd override and restart Docker."
    else
        log_pass "No unencrypted dockerd TCP socket (port 2375) detected in process args."
    fi
}

# ------------------------------------------------------------------------------
# Check 4: Disk & Space Usage
# ------------------------------------------------------------------------------
check_disk_and_space() {
    section_header "4. Disk & Docker Space Usage"

    # Host filesystem usage for DOCKER_ROOT_DIR
    local check_path="$DOCKER_ROOT_DIR"
    [[ -d "$check_path" ]] || check_path="/"
    local df_line
    df_line="$(df -Ph "$check_path" 2>/dev/null | awk 'NR==2 {print $2, $3, $4, $5, $6}')"
    if [[ -n "$df_line" ]]; then
        local sz used avail pct mnt
        read -r sz used avail pct mnt <<< "$df_line"
        DISK_USE_PCT="${pct%\%}"
        log_info "Host disk at ${mnt} (${check_path}): ${used} used / ${sz} total (${avail} free, ${pct} used)"
        if [[ "$DISK_USE_PCT" =~ ^[0-9]+$ ]]; then
            if (( DISK_USE_PCT >= 90 )); then
                log_fail "Host disk usage is critical (${pct} used on ${mnt})."
                log_issue_detail \
                    "Disk space critically low (${pct})" \
                    "Docker builds, image pulls, and container logs will fail when disk reaches 100%." \
                    "Prune unused images/containers/build cache or expand VPS disk."
            elif (( DISK_USE_PCT >= 80 )); then
                log_warn "Host disk usage is elevated (${pct} used on ${mnt})."
            else
                log_pass "Host disk usage is healthy (${pct} used on ${mnt})."
            fi
        fi
    fi

    if [[ "$DOCKER_DAEMON_RUNNING" != true ]] || { [[ "$DOCKER_ACCESSIBLE" != true ]] && [[ -z "$SUDO_PREFIX" ]]; }; then
        log_warn "Skipping 'docker system df' (daemon not accessible)."
        return 0
    fi

    local sys_df
    if sys_df="$(docker_cmd system df 2>/dev/null)"; then
        echo ""
        echo "$sys_df" | sed 's/^/  /'
        echo ""
        log_pass "Retrieved 'docker system df' space breakdown."
    else
        log_warn "Unable to run 'docker system df'."
    fi
}

# ------------------------------------------------------------------------------
# Check 5: Images, Containers, Volumes & Networks
# ------------------------------------------------------------------------------
check_inventory_and_runtime() {
    section_header "5. Images, Containers, Volumes & Networks"

    if [[ "$DOCKER_DAEMON_RUNNING" != true ]] || { [[ "$DOCKER_ACCESSIBLE" != true ]] && [[ -z "$SUDO_PREFIX" ]]; }; then
        log_warn "Skipping Docker inventory checks (daemon not accessible)."
        return 0
    fi

    # Images
    IMG_TOTAL="$(docker_cmd images -q 2>/dev/null | wc -l | tr -d ' ')"
    IMG_DANGLING="$(docker_cmd images -f dangling=true -q 2>/dev/null | wc -l | tr -d ' ')"
    log_info "Images: ${IMG_TOTAL} total (${IMG_DANGLING} dangling <none>)"

    if (( IMG_TOTAL > 0 )); then
        echo "  Recent images:"
        docker_cmd images --format '    {{.Repository}}:{{.Tag}}\t{{.ID}}\t{{.Size}}' 2>/dev/null | head -n 10
    fi

    if (( IMG_DANGLING > 0 )); then
        log_warn "Found ${IMG_DANGLING} dangling (<none>) image(s) consuming disk space."
        log_issue_detail \
            "${IMG_DANGLING} untagged dangling image(s)" \
            "Leftover intermediate or replaced image layers from builds/pulls." \
            "Run 'docker image prune -f' to reclaim space safely."
        run_logged_fix "Prune dangling images" "$( [[ "$DOCKER_ACCESSIBLE" == true ]] || echo "$SUDO_PREFIX " )docker image prune -f" || true
    else
        log_pass "No dangling images found."
    fi

    # Containers
    CNT_TOTAL="$(docker_cmd ps -aq 2>/dev/null | wc -l | tr -d ' ')"
    CNT_RUNNING="$(docker_cmd ps -q --filter status=running 2>/dev/null | wc -l | tr -d ' ')"
    CNT_STOPPED="$(docker_cmd ps -aq --filter status=exited --filter status=dead --filter status=created 2>/dev/null | wc -l | tr -d ' ')"
    CNT_UNHEALTHY="$(docker_cmd ps -q --filter health=unhealthy 2>/dev/null | wc -l | tr -d ' ')"
    CNT_RESTARTING="$(docker_cmd ps -q --filter status=restarting 2>/dev/null | wc -l | tr -d ' ')"

    log_info "Containers: ${CNT_TOTAL} total | ${CNT_RUNNING} running | ${CNT_STOPPED} stopped | ${CNT_UNHEALTHY} unhealthy | ${CNT_RESTARTING} restarting"

    if (( CNT_TOTAL > 0 )); then
        echo "  Container summary:"
        docker_cmd ps -a --format '    {{.Names}}\t{{.Image}}\t{{.Status}}' 2>/dev/null | head -n 15
    fi

    if (( CNT_UNHEALTHY > 0 )); then
        log_fail "${CNT_UNHEALTHY} container(s) are in 'unhealthy' state."
        local unhealthy_names
        unhealthy_names="$(docker_cmd ps --filter health=unhealthy --format '{{.Names}}' 2>/dev/null | tr '\n' ' ')"
        log_issue_detail \
            "Unhealthy containers: ${unhealthy_names}" \
            "Container healthcheck command is failing repeatedly." \
            "Inspect 'docker inspect --format \"{{json .State.Health}}\" <name>' and 'docker logs --tail 50 <name>'."
        add_manual_step "Inspect logs for unhealthy containers: ${unhealthy_names}"
    else
        log_pass "No unhealthy containers."
    fi

    if (( CNT_RESTARTING > 0 )); then
        log_fail "${CNT_RESTARTING} container(s) are crash-looping ('restarting' state)."
        local restarting_names
        restarting_names="$(docker_cmd ps --filter status=restarting --format '{{.Names}}' 2>/dev/null | tr '\n' ' ')"
        log_issue_detail \
            "Restarting containers: ${restarting_names}" \
            "Process inside container exits immediately and restart policy triggers a loop." \
            "Check 'docker logs --tail 50 <name>' for startup errors."
        add_manual_step "Check logs for restarting containers: ${restarting_names}"
    else
        log_pass "No crash-looping containers."
    fi

    if (( CNT_STOPPED > 0 )); then
        log_warn "${CNT_STOPPED} stopped/exited container(s) present."
        log_issue_detail \
            "Stopped containers retain writable layers on disk" \
            "Exited containers are kept until explicitly removed." \
            "Remove unused stopped containers with 'docker container prune -f' (if you no longer need their logs/state)."
        run_logged_fix "Prune stopped containers" "$( [[ "$DOCKER_ACCESSIBLE" == true ]] || echo "$SUDO_PREFIX " )docker container prune -f" || true
    else
        log_pass "No stopped containers cluttering inventory."
    fi

    # Volumes & Networks
    VOL_TOTAL="$(docker_cmd volume ls -q 2>/dev/null | wc -l | tr -d ' ')"
    VOL_DANGLING="$(docker_cmd volume ls -qf dangling=true 2>/dev/null | wc -l | tr -d ' ')"
    NET_TOTAL="$(docker_cmd network ls -q 2>/dev/null | wc -l | tr -d ' ')"
    log_info "Volumes: ${VOL_TOTAL} total (${VOL_DANGLING} unused/dangling) | Networks: ${NET_TOTAL} total"

    if (( VOL_DANGLING > 0 )); then
        log_warn "${VOL_DANGLING} dangling (unused) volume(s) found."
        add_manual_step "Review unused volumes ('docker volume ls -f dangling=true') before running 'docker volume prune' (deletes data!)."
    else
        log_pass "No dangling volumes."
    fi
}

# ------------------------------------------------------------------------------
# Check 6: Network & Registry Connectivity
# ------------------------------------------------------------------------------
check_network_and_registry() {
    section_header "6. Network & Registry Reachability"

    if have curl; then
        if curl -fsSIL --max-time 5 https://registry-1.docker.io/v2/ >/dev/null 2>&1 || \
           curl -sI --max-time 5 https://registry-1.docker.io/v2/ 2>/dev/null | grep -qE "HTTP/|401"; then
            log_pass "Docker Hub registry (registry-1.docker.io) is reachable over HTTPS."
        else
            log_warn "Could not reach https://registry-1.docker.io/v2/ within 5s (offline, firewall, or proxy)."
            log_issue_detail \
                "Docker Hub unreachable" \
                "No outbound internet/DNS, proxy required, or firewall blocking registry-1.docker.io:443." \
                "Check DNS (/etc/resolv.conf), outbound HTTPS, or configure HTTP_PROXY/HTTPS_PROXY for dockerd."
        fi
    elif have getent; then
        if getent hosts registry-1.docker.io >/dev/null 2>&1; then
            log_pass "DNS resolves registry-1.docker.io."
        else
            log_warn "DNS failed to resolve registry-1.docker.io."
        fi
    fi
}

# ------------------------------------------------------------------------------
# Health Score & Report Generation
# ------------------------------------------------------------------------------
compute_health_metrics() {
    local pass_cnt=${#FINDINGS_PASS[@]}
    local warn_cnt=${#FINDINGS_WARN[@]}
    local fail_cnt=${#FINDINGS_FAIL[@]}

    HEALTH_SCORE=$(( 100 - (fail_cnt * 20) - (warn_cnt * 5) ))
    (( HEALTH_SCORE < 0 )) && HEALTH_SCORE=0

    if (( fail_cnt > 0 )); then
        HEALTH_STATUS="CRITICAL"
    elif (( warn_cnt > 0 )); then
        HEALTH_STATUS="DEGRADED"
    else
        HEALTH_STATUS="HEALTHY"
    fi
    : "$pass_cnt"
}

resolve_report_format() {
    if [[ -n "$REPORT_FORMAT" ]]; then
        return 0
    fi
    case "$REPORT_FILE" in
        *.json) REPORT_FORMAT="json" ;;
        *.md)   REPORT_FORMAT="md" ;;
        *)      REPORT_FORMAT="text" ;;
    esac
}

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/}"
    s="${s//$'\t'/\\t}"
    printf '%s' "$s"
}

render_health_report_text() {
    local use_color="$1"
    local b="" r="" g="" y="" rd="" c=""
    if [[ "$use_color" == true ]]; then
        b="$C_BOLD"; r="$C_RESET"; g="$C_GREEN"; y="$C_YELLOW"; rd="$C_RED"; c="$C_CYAN"
    fi

    echo ""
    echo "${b}======================================================================${r}"
    echo "${b}   DOCKER HEALTH REPORT (${HEALTH_STATUS} - Score: ${HEALTH_SCORE}/100)${r}"
    echo "${b}======================================================================${r}"
    echo "Timestamp : ${REPORT_TIMESTAMP}"
    echo "Host      : ${HOST_NAME} (${OS_TYPE})"
    echo "User      : ${CURRENT_USER}"
    echo "Docker    : ${DOCKER_CLIENT_VER:-not installed} | Engine: ${DOCKER_SERVER_VER:-unavailable}"
    echo "Inventory : Images=${IMG_TOTAL} (dangling=${IMG_DANGLING}) | Containers=${CNT_TOTAL} (up=${CNT_RUNNING}, stopped=${CNT_STOPPED})"
    echo "Summary   : ${g}${#FINDINGS_PASS[@]} PASS${r}, ${y}${#FINDINGS_WARN[@]} WARN${r}, ${rd}${#FINDINGS_FAIL[@]} FAIL${r}"

    if [[ ${#ROOT_CAUSES[@]} -gt 0 ]]; then
        echo ""
        echo "${rd}${b}Identified Issues & Root Causes:${r}"
        local rc
        for rc in "${ROOT_CAUSES[@]}"; do
            echo "  - $rc"
        done
    fi

    if [[ ${#FIXES_APPLIED[@]} -gt 0 ]]; then
        echo ""
        echo "${g}${b}Fixes Applied:${r}"
        local fx
        for fx in "${FIXES_APPLIED[@]}"; do
            echo "  - $fx"
        done
    fi

    if [[ ${#MANUAL_STEPS[@]} -gt 0 ]]; then
        echo ""
        echo "${c}${b}Suggested Solutions / Next Steps:${r}"
        local ms
        for ms in "${MANUAL_STEPS[@]}"; do
            echo "  - $ms"
        done
    fi
    echo ""
}

render_health_report_markdown() {
    printf "# Docker Doctor Health Report\n\n"
    printf -- "- **Status**: %s (%d/100)\n" "$HEALTH_STATUS" "$HEALTH_SCORE"
    printf -- "- **Timestamp**: %s\n" "$REPORT_TIMESTAMP"
    printf -- "- **Host**: %s (%s)\n" "$HOST_NAME" "$OS_TYPE"
    printf -- "- **User**: %s\n" "$CURRENT_USER"
    printf -- "- **Docker Client**: %s\n" "${DOCKER_CLIENT_VER:-not installed}"
    printf -- "- **Docker Engine**: %s\n" "${DOCKER_SERVER_VER:-unavailable}"
    printf -- "- **Counts**: %d PASS, %d WARN, %d FAIL\n\n" \
        "${#FINDINGS_PASS[@]}" "${#FINDINGS_WARN[@]}" "${#FINDINGS_FAIL[@]}"

    printf "## Checks\n\n| Section | Status | Finding |\n|---|---|---|\n"
    local entry sec status msg
    for entry in "${HEALTH_CHECKS[@]+"${HEALTH_CHECKS[@]}"}"; do
        IFS=$'\x1f' read -r sec status msg <<< "$entry"
        printf "| %s | %s | %s |\n" "$sec" "$status" "$msg"
    done
    printf "\n"

    if [[ ${#ROOT_CAUSES[@]} -gt 0 ]]; then
        printf "## Issues & Root Causes\n\n"
        local rc
        for rc in "${ROOT_CAUSES[@]}"; do
            printf -- "- %s\n" "$rc"
        done
        printf "\n"
    fi

    if [[ ${#FIXES_APPLIED[@]} -gt 0 ]]; then
        printf "## Fixes Applied\n\n"
        local fx
        for fx in "${FIXES_APPLIED[@]}"; do
            printf -- "- %s\n" "$fx"
        done
        printf "\n"
    fi

    if [[ ${#MANUAL_STEPS[@]} -gt 0 ]]; then
        printf "## Suggested Solutions / Next Steps\n\n"
        local ms
        for ms in "${MANUAL_STEPS[@]}"; do
            printf -- "- %s\n" "$ms"
        done
        printf "\n"
    fi
}

render_json_array() {
    local -a items=("$@")
    local count=${#items[@]}
    if (( count == 0 )); then
        printf "[]"
        return 0
    fi
    printf "["
    local idx=0 item
    for item in "${items[@]}"; do
        (( idx > 0 )) && printf ", "
        printf "\"%s\"" "$(json_escape "$item")"
        ((idx++))
    done
    printf "]"
}

render_health_report_json() {
    printf "{\n"
    printf "  \"version\": \"%s\",\n" "$(json_escape "$SCRIPT_VERSION")"
    printf "  \"timestamp\": \"%s\",\n" "$(json_escape "$REPORT_TIMESTAMP")"
    printf "  \"host\": \"%s\",\n" "$(json_escape "$HOST_NAME")"
    printf "  \"os\": \"%s\",\n" "$(json_escape "$OS_TYPE")"
    printf "  \"user\": \"%s\",\n" "$(json_escape "$CURRENT_USER")"
    printf "  \"dry_run\": %s,\n" "$DRY_RUN"
    printf "  \"health_score\": %d,\n" "$HEALTH_SCORE"
    printf "  \"status\": \"%s\",\n" "$(json_escape "$HEALTH_STATUS")"
    printf "  \"counts\": { \"pass\": %d, \"warn\": %d, \"fail\": %d },\n" \
        "${#FINDINGS_PASS[@]}" "${#FINDINGS_WARN[@]}" "${#FINDINGS_FAIL[@]}"
    printf "  \"inventory\": { \"images\": %d, \"dangling_images\": %d, \"containers\": %d, \"running\": %d, \"stopped\": %d, \"volumes\": %d },\n" \
        "$IMG_TOTAL" "$IMG_DANGLING" "$CNT_TOTAL" "$CNT_RUNNING" "$CNT_STOPPED" "$VOL_TOTAL"
    printf "  \"root_causes\": %s,\n" "$(render_json_array "${ROOT_CAUSES[@]+"${ROOT_CAUSES[@]}"}")"
    printf "  \"fixes_applied\": %s,\n" "$(render_json_array "${FIXES_APPLIED[@]+"${FIXES_APPLIED[@]}"}")"
    printf "  \"commands_executed\": %s,\n" "$(render_json_array "${COMMANDS_EXECUTED[@]+"${COMMANDS_EXECUTED[@]}"}")"
    printf "  \"manual_steps\": %s\n" "$(render_json_array "${MANUAL_STEPS[@]+"${MANUAL_STEPS[@]}"}")"
    printf "}\n"
}

generate_health_report() {
    compute_health_metrics
    resolve_report_format

    if [[ -z "$REPORT_FILE" && "$REPORT_FORMAT" == "json" ]]; then
        render_health_report_json
    elif [[ -z "$REPORT_FILE" && "$REPORT_FORMAT" == "md" ]]; then
        render_health_report_markdown
    else
        render_health_report_text "$USE_COLOR"
    fi

    if [[ -z "$REPORT_FILE" && "$NON_INTERACTIVE" == false ]]; then
        if ask_yes_no "Would you like to save this health report to a file?" "N"; then
            local default_file="./docker-health-report-$(date +%Y%m%d_%H%M%S).md"
            REPORT_FILE="$(ask_input "Enter report file path (.txt, .md, or .json)" "$default_file")"
            REPORT_FORMAT=""
            resolve_report_format
        fi
    fi

    if [[ -n "$REPORT_FILE" ]]; then
        mkdir -p "$(dirname "$REPORT_FILE")" 2>/dev/null || true
        case "$REPORT_FORMAT" in
            json) render_health_report_json > "$REPORT_FILE" ;;
            md)   render_health_report_markdown > "$REPORT_FILE" ;;
            *)    render_health_report_text false > "$REPORT_FILE" ;;
        esac
        log_info "Saved ${REPORT_FORMAT} health report to ${REPORT_FILE}"
    fi
}

# ------------------------------------------------------------------------------
# Main Entrypoint
# ------------------------------------------------------------------------------
main() {
    parse_args "$@"
    setup_colors
    init_sudo_prefix
    print_banner

    check_docker_installation
    check_daemon_and_permissions
    check_docker_config_and_security
    check_disk_and_space
    check_inventory_and_runtime
    check_network_and_registry

    generate_health_report

    if (( ${#FINDINGS_FAIL[@]} > 0 )); then
        exit 1
    fi
    exit 0
}

main "$@"
