#!/usr/bin/env bash
# ==============================================================================
# ssh-doctor.sh - Comprehensive Interactive SSH Diagnosis & Auto-Fix Tool
# ==============================================================================
# Designed for beginners and experienced users alike to diagnose and fix SSH
# connectivity issues between a local machine and a VPS.
#
# Modes:
#   Local Mode (default) : Run on your local computer to diagnose client config,
#                          keys, ssh-agent, DNS, network/port, known_hosts, and
#                          analyze a verbose SSH handshake to pinpoint root causes.
#   VPS Mode (--vps)     : Run on the VPS (via provider web console) to check
#                          sshd service, sshd_config, firewalls, fail2ban,
#                          authorized_keys, user account status, and disk space.
#
# Usage:
#   ./ssh-doctor.sh [OPTIONS]
#
# Options:
#   --local              Force local-machine diagnostic mode
#   --vps                Force VPS-side diagnostic mode
#   --host <host>        Target VPS IP address or hostname
#   --user <user>        SSH username on the VPS
#   --port <port>        SSH port (default: 22)
#   --key <path>         Path to private SSH key
#   --dry-run            Show issues and proposed fixes without modifying files
#   --non-interactive    Skip interactive prompts (for automated health reports)
#   --no-color           Disable colored terminal output
#   --report <file>      Save health report to <file>
#   --format <fmt>       Report format: text, md, or json (default: auto/text)
#   -h, --help           Show this help message
# ==============================================================================

set -u

# ------------------------------------------------------------------------------
# Global State & Defaults
# ------------------------------------------------------------------------------
SCRIPT_VERSION="1.2.0"
MODE=""                  # "local" or "vps"
TARGET_HOST=""
TARGET_USER=""
TARGET_PORT=""
TARGET_KEY=""
TARGET_ALIAS=""
AUTH_PREF=""             # "key", "password", or "unknown"
DRY_RUN=false
NON_INTERACTIVE=false
USE_COLOR=true
REPORT_FILE=""
REPORT_FORMAT=""         # "text", "md", or "json"

# IP & Connection Diagnostic State
RESOLVED_IP=""
IP_FAMILY=""             # "ipv4", "ipv6", or "unknown"
IP_CLASS=""              # "public", "private (RFC1918)", "loopback", etc.
PORT_STATUS="unknown"    # "open", "refused", "timeout", "unreachable", "unknown"
HANDSHAKE_STAGE="not-run" # "not-run", "tcp-failed", "banner-failed", "kex-failed", "hostkey-failed", "auth-failed", "connected"
CONNECTION_VERDICT="UNKNOWN"

OS_TYPE="$(uname -s)"
BACKUP_SUFFIX=".bak.$(date +%Y%m%d_%H%M%S)"
TEMP_DIR=""
REPORT_TIMESTAMP="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"

# Tracking arrays & metrics for the Health Report
CURRENT_SECTION="General"
HEALTH_SCORE=100
HEALTH_STATUS="HEALTHY"
declare -a HEALTH_CHECKS=()
declare -a FINDINGS_PASS=()
declare -a FINDINGS_WARN=()
declare -a FINDINGS_FAIL=()
declare -a ROOT_CAUSES=()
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

# ------------------------------------------------------------------------------
# UI & Logging Helpers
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
    echo "${C_CYAN}${C_BOLD}   SSH Doctor v${SCRIPT_VERSION} - Interactive SSH Diagnostic & Fix Tool${C_RESET}"
    echo "${C_CYAN}${C_BOLD}======================================================================${C_RESET}"
    if [[ "$DRY_RUN" == true ]]; then
        echo "${C_YELLOW}${C_BOLD}   [DRY-RUN MODE] No files or system settings will be modified.${C_RESET}"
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

log_explain() {
    echo "       ${C_DIM}Why this matters: $1${C_RESET}"
}

log_fix() {
    echo "${C_MAGENTA}[FIX]${C_RESET}  $1"
}

add_root_cause() {
    local cause="$1"
    local existing
    for existing in "${ROOT_CAUSES[@]+"${ROOT_CAUSES[@]}"}"; do
        if [[ "$existing" == "$cause" ]]; then
            return 0
        fi
    done
    ROOT_CAUSES+=("$cause")
}

add_fix_applied() {
    FIXES_APPLIED+=("$1")
}

add_manual_step() {
    local step="$1"
    local existing
    for existing in "${MANUAL_STEPS[@]+"${MANUAL_STEPS[@]}"}"; do
        if [[ "$existing" == "$step" ]]; then
            return 0
        fi
    done
    MANUAL_STEPS+=("$step")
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

    while true; do
        printf "%s %s %s: " "${C_BOLD}${C_YELLOW}?${C_RESET}" "$prompt" "$hint"
        read -r reply
        reply="${reply:-$default}"
        case "$reply" in
            [Yy]|[Yy][Ee][Ss]) return 0 ;;
            [Nn]|[Nn][Oo]) return 1 ;;
            *) echo "  Please answer yes (y) or no (n)." ;;
        esac
    done
}

# Prompt user for text input with optional default.
ask_input() {
    local prompt="$1"
    local default="${2:-}"
    if [[ "$NON_INTERACTIVE" == true ]]; then
        printf "%s" "$default"
        return 0
    fi
    local reply=""
    if [[ -n "$default" ]]; then
        printf "%s %s [%s]: " "${C_BOLD}${C_CYAN}?${C_RESET}" "$prompt" "$default" >&2
    else
        printf "%s %s: " "${C_BOLD}${C_CYAN}?${C_RESET}" "$prompt" >&2
    fi
    read -r reply
    if [[ -z "$reply" && -n "$default" ]]; then
        reply="$default"
    fi
    printf "%s" "$reply"
}

# Execute a command or print it in dry-run mode.
run_fix_cmd() {
    local description="$1"
    shift
    if [[ "$DRY_RUN" == true ]]; then
        log_info "[DRY-RUN] Would run: $*"
        return 0
    fi
    if "$@"; then
        log_fix "Applied: $description"
        add_fix_applied "$description"
        return 0
    else
        log_warn "Failed to apply: $description (command: $*)"
        return 1
    fi
}

# Backup a file before modifying it.
backup_file() {
    local file="$1"
    if [[ ! -f "$file" ]]; then
        return 0
    fi
    local bak="${file}${BACKUP_SUFFIX}"
    if [[ "$DRY_RUN" == true ]]; then
        log_info "[DRY-RUN] Would backup $file -> $bak"
        return 0
    fi
    cp -p "$file" "$bak"
    log_info "Backed up $file -> $bak"
}

# Cross-platform file permissions getter (returns octal like 600, 700, 644).
get_perms() {
    local path="$1"
    if [[ "$OS_TYPE" == "Darwin" ]]; then
        stat -f "%Lp" "$path" 2>/dev/null
    else
        stat -c "%a" "$path" 2>/dev/null
    fi
}

# Cross-platform file owner getter.
get_owner() {
    local path="$1"
    if [[ "$OS_TYPE" == "Darwin" ]]; then
        stat -f "%Su" "$path" 2>/dev/null
    else
        stat -c "%U" "$path" 2>/dev/null
    fi
}

command_exists() {
    command -v "$1" >/dev/null 2>&1
}

# Check if a string is a valid IPv4 address (avoiding octal interpretation).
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

# Classify an IPv4 address range for diagnostic context.
classify_ipv4() {
    local ip="$1"
    local IFS='.'
    local -a octets
    read -ra octets <<< "$ip"
    local a=$((10#${octets[0]}))
    local b=$((10#${octets[1]}))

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

# Expand leading ~ in paths.
expand_path() {
    local p="$1"
    if [[ "$p" == "~" ]]; then
        printf "%s" "$HOME"
    elif [[ "$p" == "~/"* ]]; then
        printf "%s/%s" "$HOME" "${p#~/}"
    else
        printf "%s" "$p"
    fi
}

# ------------------------------------------------------------------------------
# CLI Argument Parsing
# ------------------------------------------------------------------------------
show_help() {
    cat <<EOF
SSH Doctor v${SCRIPT_VERSION} - Interactive SSH Diagnosis & Fix Tool

Usage:
  $(basename "$0") [OPTIONS]

Options:
  --local              Run local-machine (client) diagnostics
  --vps                Run VPS-side (server) diagnostics
  --host <host>        Target VPS IP address or hostname
  --user <user>        SSH username on the VPS (e.g., root, ubuntu)
  --port <port>        SSH port (default: 22)
  --key <path>         Path to private SSH key (e.g., ~/.ssh/id_ed25519)
  --dry-run            Diagnose and explain without modifying files
  --non-interactive    Skip interactive prompts (for automated health reports)
  --no-color           Disable colored output
  --report <file>      Save the health report to <file>
  --format <fmt>       Report format: text, md, or json (default: auto-detected)
  -h, --help           Show this help message

Examples:
  $(basename "$0")
  $(basename "$0") --host 203.0.113.10 --user ubuntu --port 22
  $(basename "$0") --local --host 203.0.113.10 --user root --non-interactive --report health.md
  $(basename "$0") --vps --non-interactive --format json --report vps-health.json
EOF
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --local)
                MODE="local"
                shift
                ;;
            --vps)
                MODE="vps"
                shift
                ;;
            --host)
                TARGET_HOST="${2:-}"
                shift 2
                ;;
            --user)
                TARGET_USER="${2:-}"
                shift 2
                ;;
            --port)
                TARGET_PORT="${2:-}"
                shift 2
                ;;
            --key)
                TARGET_KEY="${2:-}"
                shift 2
                ;;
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
                REPORT_FILE="${2:-}"
                shift 2
                ;;
            --format)
                REPORT_FORMAT="${2:-}"
                shift 2
                ;;
            -h|--help)
                show_help
                exit 0
                ;;
            *)
                echo "Unknown option: $1"
                echo "Run '$(basename "$0") --help' for usage."
                exit 1
                ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# Mode Selection
# ------------------------------------------------------------------------------
choose_mode() {
    if [[ -n "$MODE" ]]; then
        return 0
    fi

    echo "Where are you running this script right now?"
    echo "  1) ${C_BOLD}My Local Computer${C_RESET} (laptop/desktop trying to connect to a VPS)"
    echo "  2) ${C_BOLD}My VPS Server${C_RESET} (logged in via your VPS provider's web console)"
    echo ""
    local choice=""
    while true; do
        choice="$(ask_input "Enter 1 or 2" "1")"
        case "$choice" in
            1) MODE="local"; break ;;
            2) MODE="vps"; break ;;
            *) echo "  Please enter 1 or 2." ;;
        esac
    done
}

# ==============================================================================
# LOCAL MODE DIAGNOSTICS & FIXES
# ==============================================================================

# Resolve ~/.ssh/config alias/defaults for TARGET_HOST via `ssh -G`.
resolve_ssh_config_target() {
    local ssh_cfg="$HOME/.ssh/config"
    if [[ ! -f "$ssh_cfg" ]] || ! command_exists ssh; then
        return 0
    fi
    local cfg_dump
    cfg_dump="$(ssh -G "$TARGET_HOST" 2>/dev/null || true)"
    if [[ -z "$cfg_dump" ]]; then
        return 0
    fi

    local cfg_hostname cfg_user cfg_port cfg_identity
    cfg_hostname="$(printf "%s\n" "$cfg_dump" | awk '/^hostname /{print $2; exit}')"
    cfg_user="$(printf "%s\n" "$cfg_dump" | awk '/^user /{print $2; exit}')"
    cfg_port="$(printf "%s\n" "$cfg_dump" | awk '/^port /{print $2; exit}')"
    cfg_identity="$(printf "%s\n" "$cfg_dump" | awk '/^identityfile /{print $2; exit}')"

    if [[ -n "$cfg_hostname" && "$cfg_hostname" != "$TARGET_HOST" ]]; then
        log_info "Found SSH config alias '$TARGET_HOST' -> HostName: $cfg_hostname"
        TARGET_ALIAS="$TARGET_HOST"
        TARGET_HOST="$cfg_hostname"
    fi
    if [[ -z "$TARGET_USER" && -n "$cfg_user" ]]; then
        TARGET_USER="$cfg_user"
    fi
    if [[ -z "$TARGET_PORT" && -n "$cfg_port" ]]; then
        TARGET_PORT="$cfg_port"
    fi
    if [[ -z "$TARGET_KEY" && -n "$cfg_identity" ]]; then
        local expanded_id
        expanded_id="$(expand_path "$cfg_identity")"
        if [[ -f "$expanded_id" ]]; then
            TARGET_KEY="$expanded_id"
        fi
    fi
}

gather_local_inputs() {
    section_header "Step 1: Connection Details"
    echo "Let's gather a few details about the VPS you are trying to reach."
    echo "(Press Enter to accept the default shown in [brackets].)"
    echo ""

    while [[ -z "$TARGET_HOST" ]]; do
        TARGET_HOST="$(ask_input "What is your VPS IP address, domain name, or SSH config alias?")"
        # Trim whitespace
        TARGET_HOST="${TARGET_HOST#"${TARGET_HOST%%[![:space:]]*}"}"
        TARGET_HOST="${TARGET_HOST%"${TARGET_HOST##*[![:space:]]}"}"
        if [[ -z "$TARGET_HOST" ]]; then
            echo "  A host/IP is required so I know where to test."
        elif [[ "$TARGET_HOST" == *" "* ]]; then
            echo "  Hostnames/IPs cannot contain spaces. Please re-enter."
            TARGET_HOST=""
        fi
    done

    resolve_ssh_config_target

    if [[ -z "$TARGET_USER" ]]; then
        echo ""
        echo "  Common VPS usernames: 'root' (DigitalOcean/Hetzner/Vultr), 'ubuntu' (AWS/Oracle Ubuntu),"
        echo "  'admin' (Debian), 'ec2-user' (Amazon Linux), 'centos' / 'rocky' (RHEL clones)."
        TARGET_USER="$(ask_input "What username are you trying to log in with?" "root")"
    fi

    while [[ -z "$TARGET_PORT" ]] || ! [[ "$TARGET_PORT" =~ ^[0-9]+$ ]] || (( TARGET_PORT < 1 || TARGET_PORT > 65535 )); do
        if [[ -n "$TARGET_PORT" ]]; then
            echo "  Port must be a number between 1 and 65535."
        fi
        TARGET_PORT="$(ask_input "What SSH port does your VPS use?" "22")"
    done

    echo ""
    echo "How are you trying to log in?"
    echo "  1) SSH Key (recommended / most common)"
    echo "  2) Password"
    echo "  3) I'm not sure"
    local auth_choice
    auth_choice="$(ask_input "Enter 1, 2, or 3" "3")"
    case "$auth_choice" in
        1) AUTH_PREF="key" ;;
        2) AUTH_PREF="password" ;;
        *) AUTH_PREF="unknown" ;;
    esac

    log_info "Target: ${TARGET_USER}@${TARGET_HOST} (port ${TARGET_PORT}, auth: ${AUTH_PREF})"
}

check_local_ssh_client() {
    section_header "Step 2: Local SSH Client & Config Files"

    if command_exists ssh; then
        local ssh_ver
        ssh_ver="$(ssh -V 2>&1 || true)"
        log_pass "SSH client is installed: $ssh_ver"
    else
        log_fail "OpenSSH client ('ssh') is NOT installed on this machine."
        add_root_cause "OpenSSH client is missing on your local machine."
        if ask_yes_no "Would you like me to install the OpenSSH client now?" "Y"; then
            if command_exists apt-get; then
                run_fix_cmd "Update apt package index" sudo apt-get update && \
                    run_fix_cmd "Install openssh-client via apt" sudo apt-get install -y openssh-client
            elif command_exists dnf; then
                run_fix_cmd "Install openssh-clients via dnf" sudo dnf install -y openssh-clients
            elif command_exists yum; then
                run_fix_cmd "Install openssh-clients via yum" sudo yum install -y openssh-clients
            elif command_exists pacman; then
                run_fix_cmd "Install openssh via pacman" sudo pacman -Sy --noconfirm openssh
            elif command_exists brew; then
                run_fix_cmd "Install openssh via Homebrew" brew install openssh
            else
                log_warn "Could not detect package manager. Please install 'openssh-client' manually."
                add_manual_step "Install OpenSSH client using your OS package manager."
            fi
        fi
    fi

    # Check ~/.ssh directory
    local ssh_dir="$HOME/.ssh"
    if [[ ! -d "$ssh_dir" ]]; then
        log_warn "Directory $ssh_dir does not exist yet."
        log_explain "SSH stores your keys, known servers, and config inside ~/.ssh."
        if ask_yes_no "Create $ssh_dir with secure permissions (700)?" "Y"; then
            run_fix_cmd "Create $ssh_dir with mode 700" mkdir -p -m 700 "$ssh_dir"
        fi
    else
        local dir_perms
        dir_perms="$(get_perms "$ssh_dir")"
        if [[ "$dir_perms" != "700" ]]; then
            log_fail "$ssh_dir has permissions $dir_perms (must be 700)."
            log_explain "If other users on your computer can read/write ~/.ssh, SSH refuses to trust it."
            add_root_cause "Local ~/.ssh directory permissions ($dir_perms) are too open."
            if ask_yes_no "Fix $ssh_dir permissions to 700?" "Y"; then
                run_fix_cmd "chmod 700 $ssh_dir" chmod 700 "$ssh_dir"
            fi
        else
            log_pass "$ssh_dir exists with secure permissions (700)."
        fi
    fi

    # Check ~/.ssh/config
    local ssh_cfg="$ssh_dir/config"
    if [[ -f "$ssh_cfg" ]]; then
        local cfg_perms cfg_owner current_user
        cfg_perms="$(get_perms "$ssh_cfg")"
        cfg_owner="$(get_owner "$ssh_cfg")"
        current_user="$(id -un)"

        if [[ "$cfg_owner" != "$current_user" ]]; then
            log_fail "$ssh_cfg is owned by '$cfg_owner' instead of '$current_user'."
            add_root_cause "~/.ssh/config has wrong file ownership ($cfg_owner)."
            if ask_yes_no "Fix ownership of $ssh_cfg to $current_user?" "Y"; then
                run_fix_cmd "chown $current_user $ssh_cfg" sudo chown "$current_user" "$ssh_cfg"
            fi
        fi

        # OpenSSH requires config not to be writable by group or others
        if [[ "$cfg_perms" != "600" && "$cfg_perms" != "644" && "$cfg_perms" != "400" ]]; then
            log_fail "$ssh_cfg has permissions $cfg_perms (SSH requires 600)."
            log_explain "OpenSSH fails with 'Bad owner or permissions on ~/.ssh/config' if group/others can write to it."
            add_root_cause "~/.ssh/config permissions ($cfg_perms) are too permissive."
            if ask_yes_no "Fix $ssh_cfg permissions to 600?" "Y"; then
                run_fix_cmd "chmod 600 $ssh_cfg" chmod 600 "$ssh_cfg"
            fi
        else
            log_pass "$ssh_cfg permissions are valid ($cfg_perms)."
        fi

        # Check for broken IdentityFile references in ~/.ssh/config
        local line id_file expanded_id
        while IFS= read -r line; do
            if [[ "$line" =~ ^[[:space:]]*[Ii]dentity[Ff]ile[[:space:]]+(.+)$ ]]; then
                id_file="${BASH_REMATCH[1]}"
                id_file="${id_file%%#*}"
                id_file="${id_file#"${id_file%%[![:space:]]*}"}"
                id_file="${id_file%"${id_file##*[![:space:]]}"}"
                id_file="${id_file%\"}"
                id_file="${id_file#\"}"
                expanded_id="$(expand_path "$id_file")"
                if [[ ! -f "$expanded_id" ]]; then
                    log_warn "~/.ssh/config references IdentityFile '$id_file', which does not exist."
                fi
            fi
        done < "$ssh_cfg"
    else
        log_info "No $ssh_cfg file found (optional, we can create one later if helpful)."
    fi
}

check_local_ssh_keys_and_agent() {
    section_header "Step 3: Local SSH Keys & ssh-agent"
    local ssh_dir="$HOME/.ssh"
    local -a found_priv_keys=()

    # Discover private keys in ~/.ssh
    if [[ -d "$ssh_dir" ]]; then
        local f
        for f in "$ssh_dir"/*; do
            [[ -f "$f" ]] || continue
            case "$(basename "$f")" in
                config|known_hosts|known_hosts.old|authorized_keys|*.pub|*.bak.*) continue ;;
            esac
            if grep -q "PRIVATE KEY" "$f" 2>/dev/null; then
                found_priv_keys+=("$f")
            fi
        done
    fi

    if [[ -n "$TARGET_KEY" ]]; then
        TARGET_KEY="$(expand_path "$TARGET_KEY")"
        if [[ ! -f "$TARGET_KEY" ]]; then
            log_fail "Specified key '$TARGET_KEY' does not exist."
            add_root_cause "Specified SSH private key file '$TARGET_KEY' was not found."
            TARGET_KEY=""
        fi
    fi

    if [[ ${#found_priv_keys[@]} -eq 0 ]]; then
        log_warn "No SSH private keys found in $ssh_dir."
        if [[ "$AUTH_PREF" == "key" || "$AUTH_PREF" == "unknown" ]]; then
            log_explain "Without an SSH key, you can only log in with a password (and many VPS providers disable passwords by default)."
            if ask_yes_no "Would you like me to generate a new secure ed25519 SSH keypair now?" "Y"; then
                local new_key="$ssh_dir/id_ed25519"
                if [[ "$DRY_RUN" == true ]]; then
                    log_info "[DRY-RUN] Would generate $new_key"
                else
                    ssh-keygen -t ed25519 -f "$new_key" -C "${USER:-user}@$(hostname)"
                    if [[ -f "$new_key" ]]; then
                        chmod 600 "$new_key"
                        chmod 644 "${new_key}.pub"
                        log_fix "Generated new SSH keypair: $new_key"
                        add_fix_applied "Generated new ed25519 SSH keypair at $new_key"
                        found_priv_keys+=("$new_key")
                        TARGET_KEY="$new_key"
                    fi
                fi
            fi
        fi
    else
        log_pass "Found ${#found_priv_keys[@]} private key(s) in $ssh_dir:"
        local k perms pub_k
        for k in "${found_priv_keys[@]}"; do
            perms="$(get_perms "$k")"
            echo "         - $k (permissions: $perms)"
            if [[ "$perms" != "600" && "$perms" != "400" ]]; then
                log_fail "Key $k has permissions $perms (must be 600 or 400)."
                log_explain "SSH completely ignores keys with open permissions ('UNPROTECTED PRIVATE KEY FILE')."
                add_root_cause "Private key '$k' had insecure permissions ($perms)."
                if ask_yes_no "Fix permissions of $k to 600?" "Y"; then
                    run_fix_cmd "chmod 600 $k" chmod 600 "$k"
                fi
            fi
            pub_k="${k}.pub"
            if [[ ! -f "$pub_k" ]]; then
                log_warn "Public key file $pub_k is missing."
                if ask_yes_no "Regenerate $pub_k from $k?" "Y"; then
                    if [[ "$DRY_RUN" == true ]]; then
                        log_info "[DRY-RUN] Would run ssh-keygen -y -f $k > $pub_k"
                    else
                        if ssh-keygen -y -f "$k" > "$pub_k" 2>/dev/null; then
                            chmod 644 "$pub_k"
                            log_fix "Regenerated $pub_k"
                            add_fix_applied "Regenerated missing public key $pub_k"
                        else
                            log_warn "Could not regenerate $pub_k (it may require a passphrase)."
                        fi
                    fi
                fi
            fi
        done

        # Select primary key to test if not specified
        if [[ -z "$TARGET_KEY" ]]; then
            if [[ ${#found_priv_keys[@]} -eq 1 ]]; then
                TARGET_KEY="${found_priv_keys[0]}"
            else
                # Prefer id_ed25519 or id_rsa if present
                local preferred=""
                for k in "${found_priv_keys[@]}"; do
                    if [[ "$(basename "$k")" == "id_ed25519" ]]; then
                        preferred="$k"
                        break
                    elif [[ "$(basename "$k")" == "id_rsa" && -z "$preferred" ]]; then
                        preferred="$k"
                    fi
                done
                TARGET_KEY="${preferred:-${found_priv_keys[0]}}"
                if [[ "$AUTH_PREF" != "password" ]]; then
                    echo ""
                    echo "Multiple keys found. Which key should be used for this VPS?"
                    local idx=1
                    for k in "${found_priv_keys[@]}"; do
                        echo "  $idx) $k"
                        ((idx++))
                    done
                    local k_choice
                    k_choice="$(ask_input "Enter number (or press Enter for $TARGET_KEY)" "")"
                    if [[ "$k_choice" =~ ^[0-9]+$ ]] && (( k_choice >= 1 && k_choice <= ${#found_priv_keys[@]} )); then
                        TARGET_KEY="${found_priv_keys[$((k_choice - 1))]}"
                    fi
                fi
            fi
        fi
    fi

    # Check ssh-agent
    if [[ ${#found_priv_keys[@]} -gt 0 ]]; then
        if ssh-add -l >/dev/null 2>&1; then
            local loaded_count
            loaded_count="$(ssh-add -l 2>/dev/null | wc -l | tr -d ' ')"
            log_pass "ssh-agent is running with $loaded_count key(s) loaded."
            if (( loaded_count > 5 )); then
                log_warn "You have $loaded_count keys loaded in ssh-agent."
                log_explain "Many SSH servers disconnect after 5-6 failed key attempts ('Too many authentication failures')."
                add_root_cause "Too many keys loaded in ssh-agent ($loaded_count) without 'IdentitiesOnly yes'."
            fi
        else
            local rc=$?
            if [[ $rc -eq 1 ]]; then
                log_warn "ssh-agent is running, but no keys are loaded into it."
            else
                log_warn "ssh-agent does not appear to be running in this shell."
            fi
            if [[ -n "$TARGET_KEY" ]] && ask_yes_no "Load $TARGET_KEY into ssh-agent now?" "N"; then
                if [[ "$DRY_RUN" == true ]]; then
                    log_info "[DRY-RUN] Would start ssh-agent and run ssh-add $TARGET_KEY"
                else
                    if [[ -z "${SSH_AUTH_SOCK:-}" ]]; then
                        eval "$(ssh-agent -s)" >/dev/null
                    fi
                    if ssh-add "$TARGET_KEY"; then
                        log_fix "Loaded $TARGET_KEY into ssh-agent."
                        add_fix_applied "Loaded $TARGET_KEY into ssh-agent"
                    fi
                fi
            fi
        fi
    fi
}

resolve_target_ip() {
    RESOLVED_IP=""
    IP_FAMILY="unknown"
    IP_CLASS="unknown"

    if is_ipv4 "$TARGET_HOST"; then
        RESOLVED_IP="$TARGET_HOST"
        IP_FAMILY="ipv4"
        IP_CLASS="$(classify_ipv4 "$RESOLVED_IP")"
        log_pass "Target '$TARGET_HOST' is a valid IPv4 address (${IP_CLASS})."
        return 0
    elif [[ "$TARGET_HOST" == *:* ]]; then
        RESOLVED_IP="$TARGET_HOST"
        IP_FAMILY="ipv6"
        IP_CLASS="ipv6"
        log_info "Target '$TARGET_HOST' looks like an IPv6 address."
        return 0
    fi

    log_info "Resolving hostname '$TARGET_HOST'..."
    if command_exists getent; then
        RESOLVED_IP="$(getent ahosts "$TARGET_HOST" 2>/dev/null | awk '{print $1; exit}')"
    elif command_exists dig; then
        RESOLVED_IP="$(dig +short "$TARGET_HOST" 2>/dev/null | head -n1)"
    elif command_exists host; then
        RESOLVED_IP="$(host "$TARGET_HOST" 2>/dev/null | awk '/has address/{print $4; exit}')"
    elif command_exists nslookup; then
        RESOLVED_IP="$(nslookup "$TARGET_HOST" 2>/dev/null | awk '/^Address: /{print $2}' | tail -n1)"
    elif command_exists python3; then
        RESOLVED_IP="$(python3 -c "import socket,sys; print(socket.gethostbyname(sys.argv[1]))" "$TARGET_HOST" 2>/dev/null || true)"
    fi

    if [[ -z "$RESOLVED_IP" ]]; then
        log_fail "Could not resolve hostname '$TARGET_HOST' to an IP address."
        log_explain "Either the domain name has a typo, DNS records aren't set up yet, or your local internet/DNS is down."
        add_root_cause "DNS resolution failed for '$TARGET_HOST'."
        add_manual_step "Verify the domain spelling or try connecting directly with your VPS's numeric IP address."
        CONNECTION_VERDICT="DNS_FAILED"
        return 1
    fi

    if is_ipv4 "$RESOLVED_IP"; then
        IP_FAMILY="ipv4"
        IP_CLASS="$(classify_ipv4 "$RESOLVED_IP")"
    elif [[ "$RESOLVED_IP" == *:* ]]; then
        IP_FAMILY="ipv6"
        IP_CLASS="ipv6"
    fi
    log_pass "Hostname '$TARGET_HOST' resolves to $RESOLVED_IP (${IP_CLASS})."
    return 0
}

check_ip_routing_and_path() {
    local target_ip="$1"

    if [[ "$IP_CLASS" == "private (RFC1918)" || "$IP_CLASS" == "cgnat (RFC6598)" || "$IP_CLASS" == "link-local" ]]; then
        log_warn "IP $target_ip is a $IP_CLASS address (not routable on the public internet)."
        log_explain "Make sure you are on the same LAN, VPC, or VPN tunnel as this IP."
    elif [[ "$IP_CLASS" == "reserved/multicast" ]]; then
        log_fail "IP $target_ip is in a reserved/multicast range and cannot be used for SSH."
        add_root_cause "Target IP $target_ip is a $IP_CLASS address."
        CONNECTION_VERDICT="NETWORK_UNREACHABLE"
        return 1
    fi

    # Check local routing table to the target IP
    local route_info=""
    if [[ "$OS_TYPE" == "Darwin" ]] && command_exists route; then
        route_info="$(route -n get "$target_ip" 2>&1 || true)"
        if echo "$route_info" | grep -qiE "not in table|no route"; then
            log_fail "No local network route to $target_ip."
            add_root_cause "Local routing table has no route to $target_ip."
            CONNECTION_VERDICT="NETWORK_UNREACHABLE"
            return 1
        fi
        local iface gw
        iface="$(printf "%s\n" "$route_info" | awk '/interface:/{print $2; exit}')"
        gw="$(printf "%s\n" "$route_info" | awk '/gateway:/{print $2; exit}')"
        log_info "Local route to $target_ip: interface=${iface:-unknown}${gw:+, gateway=$gw}"
        if [[ "$iface" =~ ^(utun|tun|tap|wg|ppp) ]]; then
            log_warn "Traffic to $target_ip routes through VPN/tunnel interface '$iface'."
        fi
    elif command_exists ip; then
        route_info="$(ip route get "$target_ip" 2>&1 || true)"
        if echo "$route_info" | grep -qiE "unreachable|network is unreachable|invalid"; then
            log_fail "No local network route to $target_ip ($route_info)."
            add_root_cause "Local routing table has no route to $target_ip."
            add_manual_step "Check your local network connection, default gateway, or VPN status."
            CONNECTION_VERDICT="NETWORK_UNREACHABLE"
            return 1
        elif [[ -n "$route_info" ]]; then
            local one_line_route
            one_line_route="$(printf "%s" "$route_info" | head -n1 | tr -s ' ')"
            log_info "Local route to $target_ip: $one_line_route"
            if [[ "$one_line_route" =~ dev[[:space:]]+(tun|tap|wg|tailscale|zt|ppp) ]]; then
                log_warn "Traffic to $target_ip routes through VPN/tunnel interface '${BASH_REMATCH[1]}*'."
            fi
        fi
    fi

    # Quick ICMP ping check (informational only; many servers/firewalls drop ICMP)
    if command_exists ping; then
        local ping_rc=1
        if [[ "$OS_TYPE" == "Darwin" ]]; then
            ping -c 2 -W 2000 "$target_ip" >/dev/null 2>&1 && ping_rc=0
        else
            ping -c 2 -W 2 "$target_ip" >/dev/null 2>&1 && ping_rc=0
        fi
        if [[ $ping_rc -eq 0 ]]; then
            log_pass "ICMP ping to $target_ip succeeded (host is online and reachable at IP layer)."
        else
            log_info "ICMP ping to $target_ip did not reply (normal if ICMP is firewalled; testing TCP next)."
        fi
    fi

    return 0
}

run_traceroute_diagnostic() {
    local target_ip="$1"
    if command_exists traceroute; then
        log_info "Running short hop trace (max 8 hops) to $target_ip..."
        traceroute -n -m 8 -w 2 "$target_ip" 2>/dev/null | head -n 10 | sed 's/^/         /' || true
    elif command_exists tracepath; then
        log_info "Running short path trace (max 8 hops) to $target_ip..."
        tracepath -n -m 8 "$target_ip" 2>/dev/null | head -n 10 | sed 's/^/         /' || true
    fi
}

probe_tcp_port() {
    local target="$1"
    local port="$2"
    local port_err=""
    PORT_STATUS="unknown"

    if command_exists python3; then
        port_err="$(python3 -c "
import socket, sys, errno
host, port = sys.argv[1], int(sys.argv[2])
infos = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
last_err = None
for fam, stype, proto, _, sa in infos:
    s = socket.socket(fam, stype, proto)
    s.settimeout(5)
    try:
        s.connect(sa)
        print('OPEN')
        s.close()
        sys.exit(0)
    except ConnectionRefusedError:
        last_err = ('REFUSED', 2)
    except OSError as e:
        if e.errno in (errno.ENETUNREACH, errno.EHOSTUNREACH):
            last_err = ('UNREACHABLE', 3)
        else:
            last_err = ('TIMEOUT', 1)
    finally:
        s.close()
if last_err:
    print(last_err[0])
    sys.exit(last_err[1])
sys.exit(1)
" "$target" "$port" 2>&1)"
        local py_rc=$?
        case $py_rc in
            0) PORT_STATUS="open" ;;
            2) PORT_STATUS="refused" ;;
            3) PORT_STATUS="unreachable" ;;
            *) PORT_STATUS="timeout" ;;
        esac
    elif command_exists nc; then
        port_err="$(nc -z -w 5 "$target" "$port" 2>&1)"
        local nc_rc=$?
        if [[ $nc_rc -eq 0 ]]; then
            PORT_STATUS="open"
        elif echo "$port_err" | grep -qiE "refused"; then
            PORT_STATUS="refused"
        elif echo "$port_err" | grep -qiE "no route|unreachable"; then
            PORT_STATUS="unreachable"
        else
            PORT_STATUS="timeout"
        fi
    else
        # Fallback to bash /dev/tcp
        if timeout 5 bash -c "exec 3<>/dev/tcp/${target}/${port}" 2>/dev/null; then
            PORT_STATUS="open"
        else
            PORT_STATUS="timeout"
        fi
    fi
}

check_network_and_dns() {
    section_header "Step 4: IP Resolution, Routing & Port Reachability"

    if ! resolve_target_ip; then
        HANDSHAKE_STAGE="tcp-failed"
        return 1
    fi

    if ! check_ip_routing_and_path "$RESOLVED_IP"; then
        HANDSHAKE_STAGE="tcp-failed"
        return 1
    fi

    # TCP port reachability test against the resolved IP
    log_info "Testing TCP connection to ${RESOLVED_IP}:${TARGET_PORT} (5s timeout)..."
    probe_tcp_port "$RESOLVED_IP" "$TARGET_PORT"

    case "$PORT_STATUS" in
        open)
            log_pass "Port ${TARGET_PORT} on ${RESOLVED_IP} is OPEN and reachable!"
            return 0
            ;;
        refused)
            log_fail "Connection to ${RESOLVED_IP}:${TARGET_PORT} was REFUSED."
            log_explain "Your packets reached the host, but nothing is listening on port ${TARGET_PORT}."
            add_root_cause "Host ${RESOLVED_IP} refused connection on port ${TARGET_PORT} (sshd stopped, crashed, or listening on a different port)."
            add_manual_step "Open your VPS provider's Web Console and run 'ssh-doctor.sh --vps' (or check 'systemctl status ssh' and 'ss -tlnp')."
            HANDSHAKE_STAGE="tcp-failed"
            CONNECTION_VERDICT="PORT_REFUSED"
            return 1
            ;;
        unreachable)
            log_fail "Network/Host UNREACHABLE for ${RESOLVED_IP}:${TARGET_PORT}."
            log_explain "Packets could not be routed to ${RESOLVED_IP} (local routing, VPN, or upstream ICMP unreachable)."
            add_root_cause "Host ${RESOLVED_IP} is unreachable on the network."
            run_traceroute_diagnostic "$RESOLVED_IP"
            add_manual_step "Check your local internet/VPN connection and verify the target IP (${RESOLVED_IP}) is online."
            HANDSHAKE_STAGE="tcp-failed"
            CONNECTION_VERDICT="NETWORK_UNREACHABLE"
            return 1
            ;;
        timeout|*)
            log_fail "Connection to ${RESOLVED_IP}:${TARGET_PORT} TIMED OUT (filtered/blocked)."
            log_explain "No response came back. Usually a firewall (VPS ufw/iptables, Cloud Security Group, or local VPN/ISP) is dropping packets, or the host is powered off."
            add_root_cause "Port ${TARGET_PORT} on ${RESOLVED_IP} timed out (blocked by firewall/cloud security group, wrong IP, or host offline)."
            run_traceroute_diagnostic "$RESOLVED_IP"
            add_manual_step "1) Check your VPS provider dashboard: ensure the VPS is Running and its Cloud Firewall / Security Group allows inbound TCP port ${TARGET_PORT}."
            add_manual_step "2) If using a VPN or corporate/school Wi-Fi, try disconnecting VPN or testing on a mobile hotspot."
            add_manual_step "3) Open your VPS Web Console and run 'ssh-doctor.sh --vps' to check ufw/iptables."
            HANDSHAKE_STAGE="tcp-failed"
            CONNECTION_VERDICT="PORT_TIMEOUT"
            return 1
            ;;
    esac
}

check_known_hosts() {
    section_header "Step 5: Host Key Verification (known_hosts)"
    local known_hosts="$HOME/.ssh/known_hosts"

    if [[ ! -f "$known_hosts" ]]; then
        log_info "No $known_hosts file yet (it will be created on your first successful connection)."
        return 0
    fi

    local lookup_target="$TARGET_HOST"
    if [[ "$TARGET_PORT" != "22" ]]; then
        lookup_target="[${TARGET_HOST}]:${TARGET_PORT}"
    fi

    local existing_entry=""
    existing_entry="$(ssh-keygen -F "$lookup_target" -f "$known_hosts" 2>/dev/null || true)"
    if [[ -z "$existing_entry" ]]; then
        log_pass "No conflicting entry for $lookup_target in $known_hosts."
        return 0
    fi

    log_info "Found existing host key for $lookup_target in $known_hosts. Comparing with server..."
    if ! command_exists ssh-keyscan; then
        log_info "ssh-keyscan not available; skipping live host-key comparison."
        return 0
    fi

    local live_keys=""
    live_keys="$(ssh-keyscan -p "$TARGET_PORT" -T 5 "$TARGET_HOST" 2>/dev/null | grep -v '^#' || true)"
    if [[ -z "$live_keys" ]]; then
        log_warn "Could not fetch live host key from ${TARGET_HOST}:${TARGET_PORT} (port may be closed/filtered)."
        return 0
    fi

    # Compare fingerprints
    local live_fps saved_fps match=false
    live_fps="$(printf "%s\n" "$live_keys" | ssh-keygen -lf - 2>/dev/null | awk '{print $2}' || true)"
    saved_fps="$(printf "%s\n" "$existing_entry" | grep -v '^#' | ssh-keygen -lf - 2>/dev/null | awk '{print $2}' || true)"

    local fp
    for fp in $live_fps; do
        if printf "%s\n" "$saved_fps" | grep -qxF "$fp"; then
            match=true
            break
        fi
    done

    if [[ "$match" == true ]]; then
        log_pass "Server host key matches your saved $known_hosts entry."
    else
        log_fail "HOST KEY MISMATCH! Your $known_hosts has an OLD key for $lookup_target."
        log_explain "This happens when you rebuild/reinstall a VPS or reuse an IP, causing SSH to block connection with 'REMOTE HOST IDENTIFICATION HAS CHANGED!'."
        add_root_cause "Stale/mismatched host key in ~/.ssh/known_hosts for $lookup_target."
        if ask_yes_no "Remove the old host key for $lookup_target from $known_hosts?" "Y"; then
            backup_file "$known_hosts"
            run_fix_cmd "Remove stale host key for $lookup_target" ssh-keygen -R "$lookup_target" -f "$known_hosts"
        fi
    fi
}

classify_ssh_probe_failure() {
    local probe_log="$1"

    if grep -qi "UNPROTECTED PRIVATE KEY FILE" "$probe_log"; then
        HANDSHAKE_STAGE="auth-failed"
        CONNECTION_VERDICT="AUTH_FAILED"
        log_fail "Root Cause: Private key permissions are too open ('UNPROTECTED PRIVATE KEY FILE')."
        add_root_cause "Private key permissions are too open."
    fi

    if grep -qi "Connection refused" "$probe_log"; then
        HANDSHAKE_STAGE="tcp-failed"
        CONNECTION_VERDICT="PORT_REFUSED"
        log_fail "Root Cause: Connection refused on port ${TARGET_PORT}."
        add_root_cause "VPS sshd is not listening on port ${TARGET_PORT}."
    elif grep -qiE "Operation timed out|Connection timed out" "$probe_log"; then
        HANDSHAKE_STAGE="tcp-failed"
        CONNECTION_VERDICT="PORT_TIMEOUT"
        log_fail "Root Cause: Connection timed out."
        add_root_cause "Network/firewall is blocking TCP port ${TARGET_PORT}."
    elif grep -qi "Could not resolve hostname" "$probe_log"; then
        HANDSHAKE_STAGE="tcp-failed"
        CONNECTION_VERDICT="DNS_FAILED"
        log_fail "Root Cause: DNS could not resolve '${TARGET_HOST}'."
        add_root_cause "DNS resolution failed for '${TARGET_HOST}'."
    elif grep -qi "No route to host" "$probe_log"; then
        HANDSHAKE_STAGE="tcp-failed"
        CONNECTION_VERDICT="NETWORK_UNREACHABLE"
        log_fail "Root Cause: No route to host."
        add_root_cause "No network route to ${TARGET_HOST} (VPS may be offline or local network/VPN issue)."
    elif grep -qiE "Host key verification failed|REMOTE HOST IDENTIFICATION HAS CHANGED" "$probe_log"; then
        HANDSHAKE_STAGE="hostkey-failed"
        CONNECTION_VERDICT="HANDSHAKE_FAILED"
        log_fail "Root Cause: Host key verification failed."
        add_root_cause "Host key mismatch in ~/.ssh/known_hosts for ${TARGET_HOST}."
    elif grep -qiE "ProxyCommand|ProxyJump|stdio forwarding failed" "$probe_log"; then
        HANDSHAKE_STAGE="tcp-failed"
        CONNECTION_VERDICT="HANDSHAKE_FAILED"
        log_fail "Root Cause: ProxyJump / ProxyCommand failed before reaching ${TARGET_HOST}."
        add_root_cause "SSH ProxyJump or ProxyCommand failed."
    elif grep -qi "Too many authentication failures" "$probe_log"; then
        HANDSHAKE_STAGE="auth-failed"
        CONNECTION_VERDICT="AUTH_FAILED"
        log_fail "Root Cause: Too many authentication failures (server disconnected after too many key attempts)."
        add_root_cause "Too many SSH keys offered before the right one; needs 'IdentitiesOnly yes' in ~/.ssh/config."
        offer_ssh_config_entry
    elif grep -qiE "no matching host key type found|no matching key exchange method|no matching cipher" "$probe_log"; then
        HANDSHAKE_STAGE="kex-failed"
        CONNECTION_VERDICT="HANDSHAKE_FAILED"
        log_fail "Root Cause: Legacy SSH algorithm mismatch between your modern client and an older VPS."
        add_root_cause "SSH algorithm/key-type mismatch (older VPS requires legacy ssh-rsa or KEX algorithms)."
        if ask_yes_no "Add legacy compatibility options for '${TARGET_HOST}' in ~/.ssh/config?" "Y"; then
            add_legacy_ssh_config_entry
        fi
    elif grep -qiE "kex_exchange_identification|Connection closed by remote host|Connection reset by peer" "$probe_log"; then
        HANDSHAKE_STAGE="banner-failed"
        CONNECTION_VERDICT="HANDSHAKE_FAILED"
        log_fail "Root Cause: Server closed connection immediately during banner/key exchange."
        log_explain "This is commonly caused by Fail2Ban banning your IP, /etc/hosts.deny, or MaxStartups rate-limiting on the VPS."
        add_root_cause "VPS closed connection during handshake (likely Fail2Ban IP ban or /etc/hosts.deny)."
        add_manual_step "Open VPS Web Console and run 'ssh-doctor.sh --vps' to check Fail2Ban and unban your IP."
    elif grep -qi "Permission denied" "$probe_log"; then
        HANDSHAKE_STAGE="auth-failed"
        CONNECTION_VERDICT="AUTH_FAILED"
        local auth_methods=""
        auth_methods="$(grep -i "Authentications that can continue:" "$probe_log" | tail -n1 | sed 's/.*Authentications that can continue: //' || true)"
        log_fail "Root Cause: Authentication failed ('Permission denied')."
        if [[ -n "$auth_methods" ]]; then
            log_info "Server accepts these authentication methods: ${C_BOLD}${auth_methods}${C_RESET}"
        fi

        if grep -qiE "read_passphrase|passphrase|Agent admitted failure" "$probe_log"; then
            log_warn "Your private key appears to be passphrase-protected and is not loaded in ssh-agent."
            add_root_cause "Private key requires a passphrase and is not loaded in ssh-agent."
            if [[ -n "$TARGET_KEY" ]]; then
                add_manual_step "Load your key into ssh-agent before connecting: ssh-add ${TARGET_KEY}"
            fi
        fi

        if [[ "$auth_methods" == *"publickey"* ]] && [[ "$auth_methods" != *"password"* ]]; then
            log_explain "The VPS ONLY accepts SSH keys (passwords are disabled), and your key was NOT recognized by the VPS."
            add_root_cause "VPS only allows SSH keys, and your public key is not in '${TARGET_USER}'s ~/.ssh/authorized_keys on the VPS (or wrong username)."
            if [[ -n "$TARGET_KEY" && -f "${TARGET_KEY}.pub" ]]; then
                local pub_content
                pub_content="$(cat "${TARGET_KEY}.pub")"
                add_manual_step "Log into your VPS Web Console and run this command to authorize your key for user '${TARGET_USER}':"
                add_manual_step "  mkdir -p ~/.ssh && chmod 700 ~/.ssh && echo '${pub_content}' >> ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys"
                add_manual_step "Also double-check you are using the right username (e.g., 'ubuntu' vs 'root')."
            fi
        elif [[ "$auth_methods" == *"password"* ]]; then
            log_explain "The VPS accepts passwords (and possibly keys), but our automatic key test didn't succeed."
            if [[ -n "$TARGET_KEY" && -f "${TARGET_KEY}.pub" ]]; then
                add_root_cause "Your SSH key is not installed on the VPS yet (password login is enabled)."
                if ask_yes_no "Would you like to copy your public key (${TARGET_KEY}.pub) to the VPS now using ssh-copy-id? (Will ask for your VPS password once)" "Y"; then
                    if [[ "$DRY_RUN" == true ]]; then
                        log_info "[DRY-RUN] Would run: ssh-copy-id -i ${TARGET_KEY}.pub -p ${TARGET_PORT} ${TARGET_USER}@${TARGET_HOST}"
                    else
                        if ssh-copy-id -i "${TARGET_KEY}.pub" -p "$TARGET_PORT" "${TARGET_USER}@${TARGET_HOST}"; then
                            log_fix "Successfully copied your SSH key to ${TARGET_USER}@${TARGET_HOST}!"
                            add_fix_applied "Installed public key onto VPS via ssh-copy-id"
                        else
                            log_warn "ssh-copy-id failed. Your VPS password may be incorrect or password auth may be restricted."
                            add_manual_step "Verify your VPS password in your provider's dashboard or reset it via the VPS Web Console."
                        fi
                    fi
                fi
            else
                add_root_cause "Authentication failed; verify username '${TARGET_USER}' and password."
            fi
        else
            add_root_cause "Permission denied by VPS for user '${TARGET_USER}'."
        fi
    else
        HANDSHAKE_STAGE="kex-failed"
        CONNECTION_VERDICT="HANDSHAKE_FAILED"
        log_warn "Could not match a single standard error. Last 12 lines of ssh -vvv:"
        tail -n 12 "$probe_log" | sed 's/^/         /'
    fi
}

run_ssh_probe() {
    section_header "Step 6: Deep SSH Handshake Diagnosis (ssh -vvv)"
    if ! command_exists ssh; then
        log_warn "Skipping SSH probe because 'ssh' is not installed."
        return 0
    fi

    TEMP_DIR="$(mktemp -d)"
    local probe_log="$TEMP_DIR/ssh_probe.log"

    local -a ssh_cmd=(
        ssh -vvv
        -p "$TARGET_PORT"
        -o BatchMode=yes
        -o ConnectTimeout=8
        -o StrictHostKeyChecking=no
        -o UserKnownHostsFile=/dev/null
    )
    if [[ -n "$TARGET_KEY" && -f "$TARGET_KEY" ]]; then
        ssh_cmd+=(-i "$TARGET_KEY" -o IdentitiesOnly=yes)
    fi
    ssh_cmd+=("${TARGET_USER}@${TARGET_HOST}" "exit")

    log_info "Running non-destructive SSH handshake probe to ${TARGET_USER}@${TARGET_HOST}:${TARGET_PORT}..."
    "${ssh_cmd[@]}" >"$probe_log" 2>&1
    local ssh_rc=$?

    if [[ $ssh_rc -eq 0 ]]; then
        HANDSHAKE_STAGE="connected"
        CONNECTION_VERDICT="REACHABLE_AND_AUTH_OK"
        log_pass "SSH handshake & authentication SUCCEEDED with your key!"
        echo ""
        echo "  Wait — it actually connected in our test! Why might it have failed for you earlier?"
        echo "  Often it's because a wrong flag, wrong user, or ssh-config mismatch was used."
        offer_ssh_config_entry
        return 0
    fi

    echo ""
    log_warn "SSH probe failed (exit code $ssh_rc). Analyzing verbose handshake log..."

    # Check if IPv6 failed on a hostname and IPv4 (-4) works
    if [[ "$IP_FAMILY" != "ipv4" ]] && grep -qiE "Address family not supported|Network is unreachable" "$probe_log"; then
        local ipv4_probe_log="$TEMP_DIR/ssh_probe_v4.log"
        if ssh -4 -p "$TARGET_PORT" -o BatchMode=yes -o ConnectTimeout=5 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null \
            ${TARGET_KEY:+-i "$TARGET_KEY" -o IdentitiesOnly=yes} "${TARGET_USER}@${TARGET_HOST}" "exit" >"$ipv4_probe_log" 2>&1; then
            log_warn "IPv6 connection failed, but IPv4 (ssh -4) SUCCEEDED!"
            add_root_cause "IPv6 routing/connectivity to ${TARGET_HOST} is broken, while IPv4 works."
            add_manual_step "Connect using 'ssh -4 ${TARGET_USER}@${TARGET_HOST}' or add 'AddressFamily inet' to ~/.ssh/config."
            HANDSHAKE_STAGE="connected"
            CONNECTION_VERDICT="REACHABLE_AND_AUTH_OK"
            return 0
        fi
    fi

    classify_ssh_probe_failure "$probe_log"

    echo ""
    if ask_yes_no "Would you like to save/update a clean shortcut in ~/.ssh/config for easy connecting?" "N"; then
        offer_ssh_config_entry
    fi
}

offer_ssh_config_entry() {
    local ssh_cfg="$HOME/.ssh/config"
    local default_alias="${TARGET_ALIAS:-my-vps}"
    local alias_name
    alias_name="$(ask_input "Choose a short nickname for this VPS (e.g., my-vps)" "$default_alias")"
    [[ -z "$alias_name" ]] && return 0

    if [[ -f "$ssh_cfg" ]] && grep -qE "^[[:space:]]*Host[[:space:]]+${alias_name}([[:space:]]|$)" "$ssh_cfg"; then
        log_warn "A 'Host ${alias_name}' entry already exists in $ssh_cfg."
        if ! ask_yes_no "Append a new entry anyway (or skip)?" "N"; then
            return 0
        fi
    fi

    if [[ "$DRY_RUN" == true ]]; then
        log_info "[DRY-RUN] Would add Host $alias_name to $ssh_cfg"
        return 0
    fi

    mkdir -p -m 700 "$HOME/.ssh"
    touch "$ssh_cfg"
    chmod 600 "$ssh_cfg"
    backup_file "$ssh_cfg"

    {
        echo ""
        echo "# Added by ssh-doctor.sh on $(date +%Y-%m-%d)"
        echo "Host ${alias_name}"
        echo "    HostName ${TARGET_HOST}"
        echo "    User ${TARGET_USER}"
        echo "    Port ${TARGET_PORT}"
        if [[ -n "$TARGET_KEY" ]]; then
            echo "    IdentityFile ${TARGET_KEY}"
            echo "    IdentitiesOnly yes"
        fi
        echo "    ServerAliveInterval 60"
        echo "    ServerAliveCountMax 3"
    } >> "$ssh_cfg"

    log_fix "Added shortcut 'Host ${alias_name}' to $ssh_cfg. You can now connect by simply typing: ssh ${alias_name}"
    add_fix_applied "Added 'Host ${alias_name}' config entry to $ssh_cfg"
    TARGET_ALIAS="$alias_name"
}

add_legacy_ssh_config_entry() {
    local ssh_cfg="$HOME/.ssh/config"
    if [[ "$DRY_RUN" == true ]]; then
        log_info "[DRY-RUN] Would add legacy algorithm compatibility for $TARGET_HOST to $ssh_cfg"
        return 0
    fi
    mkdir -p -m 700 "$HOME/.ssh"
    touch "$ssh_cfg"
    chmod 600 "$ssh_cfg"
    backup_file "$ssh_cfg"

    {
        echo ""
        echo "# Legacy compatibility added by ssh-doctor.sh on $(date +%Y-%m-%d)"
        echo "Host ${TARGET_HOST}"
        echo "    HostkeyAlgorithms +ssh-rsa"
        echo "    PubkeyAcceptedAlgorithms +ssh-rsa"
    } >> "$ssh_cfg"

    log_fix "Added legacy algorithm compatibility for ${TARGET_HOST} in $ssh_cfg."
    add_fix_applied "Added legacy HostkeyAlgorithms/PubkeyAcceptedAlgorithms to $ssh_cfg"
}

# ==============================================================================
# VPS MODE DIAGNOSTICS & FIXES
# ==============================================================================

run_vps_diagnostics() {
    section_header "VPS Mode: Checking Privileges"
    if [[ "$(id -u)" -ne 0 ]]; then
        log_warn "You are not running as root. Some checks and fixes require 'sudo'."
        if ! command_exists sudo; then
            log_fail "Neither root nor 'sudo' is available. Please run as root."
            return 1
        fi
    else
        log_pass "Running as root."
    fi

    local SUDO=""
    if [[ "$(id -u)" -ne 0 ]]; then
        SUDO="sudo"
    fi

    # 1. Determine SSH service name (ssh vs sshd)
    section_header "VPS Step 1: SSH Server (sshd) Service & Config"
    local ssh_svc=""
    if command_exists systemctl; then
        if systemctl list-unit-files 2>/dev/null | grep -qE '^ssh\.service'; then
            ssh_svc="ssh"
        elif systemctl list-unit-files 2>/dev/null | grep -qE '^sshd\.service'; then
            ssh_svc="sshd"
        fi
    fi

    if ! command_exists sshd; then
        log_fail "OpenSSH server ('sshd') is NOT installed on this VPS!"
        add_root_cause "openssh-server is not installed on the VPS."
        if ask_yes_no "Install openssh-server now?" "Y"; then
            if command_exists apt-get; then
                run_fix_cmd "Update apt package index" $SUDO apt-get update && \
                    run_fix_cmd "Install openssh-server" $SUDO apt-get install -y openssh-server
            elif command_exists dnf; then
                run_fix_cmd "Install openssh-server" $SUDO dnf install -y openssh-server
            elif command_exists yum; then
                run_fix_cmd "Install openssh-server" $SUDO yum install -y openssh-server
            fi
        fi
    else
        log_pass "OpenSSH server ('sshd') binary is installed."
    fi

    # Check if sshd service is active
    if [[ -n "$ssh_svc" ]]; then
        if $SUDO systemctl is-active --quiet "$ssh_svc"; then
            log_pass "SSH service ('$ssh_svc') is running."
        else
            log_fail "SSH service ('$ssh_svc') is NOT running!"
            add_root_cause "SSH service ('$ssh_svc') was stopped on the VPS."
            if ask_yes_no "Start and enable '$ssh_svc' now?" "Y"; then
                run_fix_cmd "Enable and start $ssh_svc" $SUDO systemctl enable --now "$ssh_svc"
            fi
        fi
    fi

    # Validate sshd_config syntax
    if command_exists sshd; then
        local sshd_test_out
        if sshd_test_out="$($SUDO sshd -t 2>&1)"; then
            log_pass "/etc/ssh/sshd_config syntax is valid."
        else
            log_fail "/etc/ssh/sshd_config has a SYNTAX ERROR! sshd cannot start/reload:"
            echo "$sshd_test_out" | sed 's/^/         /'
            add_root_cause "Invalid syntax in /etc/ssh/sshd_config."
            add_manual_step "Fix the syntax error shown above in /etc/ssh/sshd_config and run 'sshd -t'."
        fi
    fi

    # Inspect effective sshd settings
    local listen_port="22"
    local sshd_dump=""
    if command_exists sshd; then
        sshd_dump="$($SUDO sshd -T 2>/dev/null || true)"
    fi

    if [[ -n "$sshd_dump" ]]; then
        listen_port="$(printf "%s\n" "$sshd_dump" | awk '/^port /{print $2; exit}')"
        local pubkey_auth pass_auth root_login allow_users
        pubkey_auth="$(printf "%s\n" "$sshd_dump" | awk '/^pubkeyauthentication /{print $2; exit}')"
        pass_auth="$(printf "%s\n" "$sshd_dump" | awk '/^passwordauthentication /{print $2; exit}')"
        root_login="$(printf "%s\n" "$sshd_dump" | awk '/^permitrootlogin /{print $2; exit}')"
        allow_users="$(printf "%s\n" "$sshd_dump" | awk '/^allowusers /{for(i=2;i<=NF;i++) printf $i" "; print ""}')"

        log_info "Effective sshd settings: Port=${listen_port}, PubkeyAuth=${pubkey_auth}, PasswordAuth=${pass_auth}, PermitRootLogin=${root_login}"
        if [[ -n "$allow_users" ]]; then
            log_warn "AllowUsers is restricted to: $allow_users"
        fi

        if [[ "$pubkey_auth" == "no" ]]; then
            log_fail "PubkeyAuthentication is set to 'no'!"
            add_root_cause "PubkeyAuthentication is disabled in sshd_config."
            if ask_yes_no "Enable PubkeyAuthentication in /etc/ssh/sshd_config?" "Y"; then
                update_sshd_option "PubkeyAuthentication" "yes" "$SUDO" "$ssh_svc"
            fi
        fi

        if [[ "$pass_auth" == "no" ]]; then
            log_warn "PasswordAuthentication is 'no' (only SSH keys can log in)."
            if ask_yes_no "Do you want to temporarily enable PasswordAuthentication (yes)?" "N"; then
                update_sshd_option "PasswordAuthentication" "yes" "$SUDO" "$ssh_svc"
            fi
        fi

        if [[ "$root_login" == "no" ]]; then
            log_warn "PermitRootLogin is 'no' (logging in as 'root' is blocked; use a non-root user like 'ubuntu')."
            if ask_yes_no "Do you need to allow root login via SSH key (PermitRootLogin prohibit-password)?" "N"; then
                update_sshd_option "PermitRootLogin" "prohibit-password" "$SUDO" "$ssh_svc"
            fi
        fi
    fi

    # Check listening sockets
    if command_exists ss; then
        if $SUDO ss -tlnp | grep -qE ":${listen_port}[[:space:]]"; then
            log_pass "sshd is actively listening on port ${listen_port}."
        else
            log_fail "Nothing is listening on port ${listen_port}!"
            add_root_cause "No process is listening on TCP port ${listen_port}."
        fi
    fi

    # 2. Check Firewalls
    section_header "VPS Step 2: VPS Firewall (UFW / firewalld / iptables)"
    if command_exists ufw; then
        local ufw_status
        ufw_status="$($SUDO ufw status 2>/dev/null || true)"
        if echo "$ufw_status" | grep -qi "Status: active"; then
            if echo "$ufw_status" | grep -qE "(^|[[:space:]])(${listen_port}/tcp|OpenSSH|SSH)([[:space:]]|$).*ALLOW"; then
                log_pass "UFW firewall is active and allows port ${listen_port}."
            else
                log_fail "UFW firewall is ACTIVE and does NOT appear to allow port ${listen_port}!"
                add_root_cause "VPS UFW firewall is blocking port ${listen_port}."
                if ask_yes_no "Allow port ${listen_port}/tcp in UFW now?" "Y"; then
                    run_fix_cmd "Allow ${listen_port}/tcp in UFW" $SUDO ufw allow "${listen_port}/tcp"
                fi
            fi
        else
            log_pass "UFW is inactive."
        fi
    fi

    if command_exists firewall-cmd && $SUDO firewall-cmd --state >/dev/null 2>&1; then
        if $SUDO firewall-cmd --list-ports 2>/dev/null | grep -q "${listen_port}/tcp" || \
           { [[ "$listen_port" == "22" ]] && $SUDO firewall-cmd --list-services 2>/dev/null | grep -qw "ssh"; }; then
            log_pass "firewalld is active and allows port ${listen_port}."
        else
            log_fail "firewalld is active and may be blocking port ${listen_port}!"
            add_root_cause "VPS firewalld is blocking port ${listen_port}."
            if ask_yes_no "Allow port ${listen_port}/tcp in firewalld permanently?" "Y"; then
                run_fix_cmd "Allow ${listen_port}/tcp in firewalld" $SUDO firewall-cmd --permanent --add-port="${listen_port}/tcp" && \
                    run_fix_cmd "Reload firewalld" $SUDO firewall-cmd --reload
            fi
        fi
    fi

    # 3. Check Fail2Ban
    section_header "VPS Step 3: Fail2Ban & IP Bans"
    if command_exists fail2ban-client && $SUDO fail2ban-client status sshd >/dev/null 2>&1; then
        local banned_ips
        banned_ips="$($SUDO fail2ban-client status sshd 2>/dev/null | awk -F: '/Banned IP list/{print $2}' | xargs)"
        if [[ -n "$banned_ips" ]]; then
            log_warn "Fail2Ban currently has banned IPs in 'sshd' jail: $banned_ips"
            if ask_yes_no "Would you like to unban an IP address?" "Y"; then
                local ip_to_unban
                ip_to_unban="$(ask_input "Enter IP to unban (or 'all' to unban all)" "all")"
                if [[ "$ip_to_unban" == "all" ]]; then
                    local bip
                    for bip in $banned_ips; do
                        run_fix_cmd "Unban $bip from fail2ban sshd" $SUDO fail2ban-client set sshd unbanip "$bip"
                    done
                elif [[ -n "$ip_to_unban" ]]; then
                    run_fix_cmd "Unban $ip_to_unban from fail2ban sshd" $SUDO fail2ban-client set sshd unbanip "$ip_to_unban"
                fi
            fi
        else
            log_pass "Fail2Ban is running with no currently banned IPs in 'sshd'."
        fi
    else
        log_info "Fail2Ban 'sshd' jail not active."
    fi

    # 4. Check User Account & authorized_keys
    section_header "VPS Step 4: User Account & authorized_keys"
    local check_user="${TARGET_USER:-}"
    if [[ -z "$check_user" ]]; then
        check_user="$(ask_input "Which VPS username are you trying to log in as?" "root")"
    fi

    if ! id "$check_user" >/dev/null 2>&1; then
        log_fail "User '$check_user' does NOT exist on this VPS!"
        add_root_cause "Target user '$check_user' does not exist on the VPS."
    else
        log_pass "User '$check_user' exists on this VPS."
        local user_home user_shell
        user_home="$(eval echo "~${check_user}")"
        user_shell="$(getent passwd "$check_user" | cut -d: -f7)"

        if [[ "$user_shell" == */nologin || "$user_shell" == */false ]]; then
            log_fail "User '$check_user' has a disabled login shell ($user_shell)."
            add_root_cause "User '$check_user' shell is set to $user_shell."
        fi

        # Check home directory permissions (sshd StrictModes fails if group/world writable)
        if [[ -d "$user_home" ]]; then
            local home_perms
            home_perms="$(get_perms "$user_home")"
            if [[ "$home_perms" =~ [2367]$ || "$home_perms" =~ [2367].$ ]]; then
                log_fail "Home directory $user_home has permissions $home_perms (group/world writable breaks SSH!)."
                add_root_cause "$user_home is group/world writable ($home_perms), causing sshd StrictModes to reject keys."
                if ask_yes_no "Fix $user_home permissions to 755?" "Y"; then
                    run_fix_cmd "chmod 755 $user_home" $SUDO chmod 755 "$user_home"
                fi
            fi
        fi

        local u_ssh="${user_home}/.ssh"
        local u_auth="${u_ssh}/authorized_keys"
        if [[ ! -d "$u_ssh" ]]; then
            log_warn "$u_ssh does not exist for user '$check_user'."
        else
            local ussh_perms
            ussh_perms="$(get_perms "$u_ssh")"
            if [[ "$ussh_perms" != "700" ]]; then
                log_fail "$u_ssh has permissions $ussh_perms (must be 700)."
                add_root_cause "VPS $u_ssh permissions ($ussh_perms) are incorrect."
                if ask_yes_no "Fix $u_ssh permissions to 700 and owner to $check_user?" "Y"; then
                    run_fix_cmd "chmod 700 $u_ssh" $SUDO chmod 700 "$u_ssh"
                    run_fix_cmd "chown $check_user $u_ssh" $SUDO chown "$check_user:$check_user" "$u_ssh"
                fi
            fi
        fi

        if [[ ! -f "$u_auth" ]]; then
            log_warn "$u_auth does not exist (no SSH keys are authorized for '$check_user')."
        else
            local auth_perms key_count
            auth_perms="$(get_perms "$u_auth")"
            key_count="$(grep -cE '^(ssh-|ecdsa-)' "$u_auth" 2>/dev/null || echo 0)"
            log_info "$u_auth contains $key_count public key(s) (permissions: $auth_perms)."
            if [[ "$auth_perms" != "600" && "$auth_perms" != "644" ]]; then
                log_fail "$u_auth has permissions $auth_perms (must be 600)."
                add_root_cause "VPS $u_auth permissions ($auth_perms) are too open."
                if ask_yes_no "Fix $u_auth permissions to 600 and owner to $check_user?" "Y"; then
                    run_fix_cmd "chmod 600 $u_auth" $SUDO chmod 600 "$u_auth"
                    run_fix_cmd "chown $check_user $u_auth" $SUDO chown "$check_user:$check_user" "$u_auth"
                fi
            fi
        fi

        if ask_yes_no "Would you like to paste your local public key (id_ed25519.pub) to authorize it for '$check_user'?" "N"; then
            local pasted_key
            pasted_key="$(ask_input "Paste your full public key line (starts with ssh-ed25519 or ssh-rsa)")"
            if [[ "$pasted_key" =~ ^(ssh-|ecdsa-) ]]; then
                if [[ "$DRY_RUN" == true ]]; then
                    log_info "[DRY-RUN] Would append key to $u_auth"
                else
                    $SUDO mkdir -p -m 700 "$u_ssh"
                    printf "%s\n" "$pasted_key" | $SUDO tee -a "$u_auth" >/dev/null
                    $SUDO chmod 600 "$u_auth"
                    $SUDO chown -R "$check_user:$check_user" "$u_ssh"
                    log_fix "Authorized public key in $u_auth."
                    add_fix_applied "Added public key to $u_auth"
                fi
            else
                log_warn "That did not look like a valid SSH public key (should start with ssh-ed25519, ssh-rsa, etc.)."
            fi
        fi
    fi

    # 5. Disk space check
    section_header "VPS Step 5: Disk Space"
    local disk_pct
    disk_pct="$(df -P / | awk 'NR==2 {gsub("%",""); print $5}')"
    if (( disk_pct >= 98 )); then
        log_fail "Root filesystem '/' is ${disk_pct}% full! Full disks break SSH logins and PAM."
        add_root_cause "VPS disk space is critically full (${disk_pct}%)."
        add_manual_step "Free up disk space on the VPS (e.g., 'journalctl --vacuum-time=3d' or remove large logs/files)."
    else
        log_pass "Root filesystem '/' usage is healthy (${disk_pct}%)."
    fi

    add_manual_step "Reminder: Also verify your Cloud Provider's external Firewall / Security Group allows inbound TCP port ${listen_port}."
}

update_sshd_option() {
    local key="$1"
    local val="$2"
    local sudo_cmd="$3"
    local svc="$4"
    local cfg="/etc/ssh/sshd_config"

    if [[ "$DRY_RUN" == true ]]; then
        log_info "[DRY-RUN] Would set '$key $val' in $cfg and reload $svc"
        return 0
    fi

    $sudo_cmd cp -p "$cfg" "${cfg}${BACKUP_SUFFIX}"
    if $sudo_cmd grep -qE "^[[:space:]]*#?[[:space:]]*${key}[[:space:]]+" "$cfg"; then
        $sudo_cmd sed -i -E "s|^[[:space:]]*#?[[:space:]]*${key}[[:space:]]+.*|${key} ${val}|" "$cfg"
    else
        printf "\n%s %s\n" "$key" "$val" | $sudo_cmd tee -a "$cfg" >/dev/null
    fi

    if $sudo_cmd sshd -t; then
        if [[ -n "$svc" ]]; then
            $sudo_cmd systemctl reload "$svc"
        fi
        log_fix "Set '${key} ${val}' in $cfg and reloaded SSH."
        add_fix_applied "Updated ${key}=${val} in /etc/ssh/sshd_config"
    else
        log_fail "sshd -t failed after editing! Restoring backup..."
        $sudo_cmd mv "${cfg}${BACKUP_SUFFIX}" "$cfg"
    fi
}

# ==============================================================================
# Health Report Engine
# ==============================================================================
compute_health_metrics() {
    local pass_count=${#FINDINGS_PASS[@]}
    local warn_count=${#FINDINGS_WARN[@]}
    local fail_count=${#FINDINGS_FAIL[@]}
    local total=$(( pass_count + warn_count + fail_count ))

    if (( total == 0 )); then
        HEALTH_SCORE=100
    else
        HEALTH_SCORE=$(( (pass_count * 100 + warn_count * 50) / total ))
    fi

    if (( fail_count > 0 || HEALTH_SCORE < 60 )); then
        HEALTH_STATUS="CRITICAL"
    elif (( warn_count > 0 || HEALTH_SCORE < 90 )); then
        HEALTH_STATUS="DEGRADED"
    else
        HEALTH_STATUS="HEALTHY"
    fi
}

resolve_report_format() {
    if [[ -n "$REPORT_FORMAT" ]]; then
        case "$REPORT_FORMAT" in
            text|md|json) return 0 ;;
            markdown) REPORT_FORMAT="md"; return 0 ;;
            *) log_warn "Unknown format '$REPORT_FORMAT'; defaulting to text."; REPORT_FORMAT="text"; return 0 ;;
        esac
    fi
    case "$REPORT_FILE" in
        *.json) REPORT_FORMAT="json" ;;
        *.md|*.markdown) REPORT_FORMAT="md" ;;
        *) REPORT_FORMAT="text" ;;
    esac
}

json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\t'/\\t}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\n'/\\n}"
    printf "%s" "$s"
}

build_test_ssh_command() {
    if [[ "$MODE" != "local" || -z "$TARGET_HOST" ]]; then
        return 0
    fi
    if [[ -n "$TARGET_ALIAS" ]]; then
        printf "ssh %s" "$TARGET_ALIAS"
    else
        local key_flag=""
        [[ -n "$TARGET_KEY" ]] && key_flag="-i ${TARGET_KEY} "
        local port_flag=""
        [[ -n "$TARGET_PORT" && "$TARGET_PORT" != "22" ]] && port_flag="-p ${TARGET_PORT} "
        printf "ssh %s%s%s@%s" "$key_flag" "$port_flag" "${TARGET_USER:-root}" "$TARGET_HOST"
    fi
}

render_health_report_text() {
    local use_ansi="${1:-true}"
    local c_reset="" c_bold="" c_dim="" c_red="" c_green="" c_yellow="" c_cyan="" c_status=""
    if [[ "$use_ansi" == true ]]; then
        c_reset="$C_RESET"
        c_bold="$C_BOLD"
        c_dim="$C_DIM"
        c_red="$C_RED"
        c_green="$C_GREEN"
        c_yellow="$C_YELLOW"
        c_cyan="$C_CYAN"
        case "$HEALTH_STATUS" in
            HEALTHY)  c_status="$C_GREEN" ;;
            DEGRADED) c_status="$C_YELLOW" ;;
            CRITICAL) c_status="$C_RED" ;;
        esac
    fi

    # Build 20-char ASCII score bar
    local filled=$(( HEALTH_SCORE / 5 ))
    local empty=$(( 20 - filled ))
    local bar="" i
    for (( i=0; i<filled; i++ )); do bar+="#"; done
    for (( i=0; i<empty; i++ )); do bar+="-"; done

    local target_display="N/A (local VPS)"
    if [[ "$MODE" == "local" ]]; then
        target_display="${TARGET_USER:-?} @ ${TARGET_HOST:-?} : ${TARGET_PORT:-22}"
    fi

    printf "\n"
    printf "%s%s======================================================================%s\n" "$c_cyan" "$c_bold" "$c_reset"
    printf "%s%s                         SSH HEALTH REPORT                            %s\n" "$c_cyan" "$c_bold" "$c_reset"
    printf "%s%s======================================================================%s\n" "$c_cyan" "$c_bold" "$c_reset"
    printf "Generated   : %s\n" "$REPORT_TIMESTAMP"
    printf "Machine     : %s (%s)\n" "$(hostname 2>/dev/null || echo unknown)" "$OS_TYPE"
    printf "Mode        : %s (dry-run: %s)\n" "$MODE" "$DRY_RUN"
    printf "Target      : %s\n" "$target_display"
    if [[ "$MODE" == "local" ]]; then
        printf "Resolved IP : %s (%s) | Port: %s | Stage: %s\n" \
            "${RESOLVED_IP:-unresolved}" "${IP_CLASS:-unknown}" "$PORT_STATUS" "$HANDSHAKE_STAGE"
        printf "Verdict     : %s%s%s\n" "$c_bold" "$CONNECTION_VERDICT" "$c_reset"
    fi
    printf "\n"
    printf "Health Score: %s%s%d%% [%s] (%s)%s\n" "$c_status" "$c_bold" "$HEALTH_SCORE" "$bar" "$HEALTH_STATUS" "$c_reset"
    printf "Checks      : %s%d Passed%s | %s%d Warnings%s | %s%d Failed%s\n" \
        "$c_green" "${#FINDINGS_PASS[@]}" "$c_reset" \
        "$c_yellow" "${#FINDINGS_WARN[@]}" "$c_reset" \
        "$c_red" "${#FINDINGS_FAIL[@]}" "$c_reset"

    if [[ ${#HEALTH_CHECKS[@]} -gt 0 ]]; then
        printf "\n%sDetailed Check Results:%s\n" "$c_bold" "$c_reset"
        local last_sec="" entry sec status msg
        for entry in "${HEALTH_CHECKS[@]}"; do
            IFS=$'\x1f' read -r sec status msg <<< "$entry"
            if [[ "$sec" != "$last_sec" ]]; then
                printf "  %s[%s]%s\n" "$c_cyan" "$sec" "$c_reset"
                last_sec="$sec"
            fi
            local tag_color="$c_reset"
            case "$status" in
                PASS) tag_color="$c_green" ;;
                WARN) tag_color="$c_yellow" ;;
                FAIL) tag_color="$c_red" ;;
            esac
            printf "    %s[%-4s]%s %s\n" "$tag_color" "$status" "$c_reset" "$msg"
        done
    fi

    printf "\n%s%sRoot Causes Identified:%s\n" "$c_red" "$c_bold" "$c_reset"
    if [[ ${#ROOT_CAUSES[@]} -eq 0 ]]; then
        printf "  - None! Your SSH configuration looks healthy.\n"
    else
        local rc
        for rc in "${ROOT_CAUSES[@]}"; do
            printf "  * %s\n" "$rc"
        done
    fi

    printf "\n%s%sFixes Applied Automatically:%s\n" "$c_green" "$c_bold" "$c_reset"
    if [[ ${#FIXES_APPLIED[@]} -eq 0 ]]; then
        printf "  - None.\n"
    else
        local fx
        for fx in "${FIXES_APPLIED[@]}"; do
            printf "  + %s\n" "$fx"
        done
    fi

    if [[ ${#MANUAL_STEPS[@]} -gt 0 ]]; then
        printf "\n%s%sRecommended Next Steps:%s\n" "$c_yellow" "$c_bold" "$c_reset"
        local ms
        for ms in "${MANUAL_STEPS[@]}"; do
            printf "  -> %s\n" "$ms"
        done
    fi

    local test_cmd
    test_cmd="$(build_test_ssh_command)"
    if [[ -n "$test_cmd" ]]; then
        printf "\n%sTest Connection Command:%s\n" "$c_bold" "$c_reset"
        printf "  %s\n" "$test_cmd"
    fi
    printf "%s%s======================================================================%s\n" "$c_cyan" "$c_bold" "$c_reset"
}

render_health_report_markdown() {
    local target_display="N/A (local VPS)"
    if [[ "$MODE" == "local" ]]; then
        target_display="\`${TARGET_USER:-?}@${TARGET_HOST:-?}:${TARGET_PORT:-22}\`"
    fi

    printf "# SSH Health Report\n\n"
    printf "| Metric | Value |\n"
    printf "| --- | --- |\n"
    printf "| **Generated** | %s |\n" "$REPORT_TIMESTAMP"
    printf "| **Machine** | %s (%s) |\n" "$(hostname 2>/dev/null || echo unknown)" "$OS_TYPE"
    printf "| **Mode** | %s (dry-run: %s) |\n" "$MODE" "$DRY_RUN"
    printf "| **Target** | %s |\n" "$target_display"
    if [[ "$MODE" == "local" ]]; then
        printf "| **Resolved IP** | %s (%s) |\n" "${RESOLVED_IP:-unresolved}" "${IP_CLASS:-unknown}"
        printf "| **Port / Stage** | %s / %s |\n" "$PORT_STATUS" "$HANDSHAKE_STAGE"
        printf "| **Verdict** | **%s** |\n" "$CONNECTION_VERDICT"
    fi
    printf "| **Health Score** | **%d%% (%s)** |\n" "$HEALTH_SCORE" "$HEALTH_STATUS"
    printf "| **Checks** | %d Passed / %d Warnings / %d Failed |\n\n" \
        "${#FINDINGS_PASS[@]}" "${#FINDINGS_WARN[@]}" "${#FINDINGS_FAIL[@]}"

    printf "## Detailed Checks\n\n"
    if [[ ${#HEALTH_CHECKS[@]} -eq 0 ]]; then
        printf "_No checks recorded._\n\n"
    else
        local last_sec="" entry sec status msg
        for entry in "${HEALTH_CHECKS[@]}"; do
            IFS=$'\x1f' read -r sec status msg <<< "$entry"
            if [[ "$sec" != "$last_sec" ]]; then
                printf "### %s\n\n" "$sec"
                last_sec="$sec"
            fi
            local icon="[PASS]"
            [[ "$status" == "WARN" ]] && icon="[WARN]"
            [[ "$status" == "FAIL" ]] && icon="[FAIL]"
            printf -- "- **%s** %s\n" "$icon" "$msg"
        done
        printf "\n"
    fi

    printf "## Root Causes Identified\n\n"
    if [[ ${#ROOT_CAUSES[@]} -eq 0 ]]; then
        printf -- "- None! Your SSH configuration looks healthy.\n\n"
    else
        local rc
        for rc in "${ROOT_CAUSES[@]}"; do
            printf -- "- %s\n" "$rc"
        done
        printf "\n"
    fi

    printf "## Fixes Applied Automatically\n\n"
    if [[ ${#FIXES_APPLIED[@]} -eq 0 ]]; then
        printf -- "- None.\n\n"
    else
        local fx
        for fx in "${FIXES_APPLIED[@]}"; do
            printf -- "- %s\n" "$fx"
        done
        printf "\n"
    fi

    if [[ ${#MANUAL_STEPS[@]} -gt 0 ]]; then
        printf "## Recommended Next Steps\n\n"
        local ms
        for ms in "${MANUAL_STEPS[@]}"; do
            printf -- "- %s\n" "$ms"
        done
        printf "\n"
    fi

    local test_cmd
    test_cmd="$(build_test_ssh_command)"
    if [[ -n "$test_cmd" ]]; then
        printf "## Test Connection Command\n\n\`\`\`bash\n%s\n\`\`\`\n" "$test_cmd"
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
    local host_name
    host_name="$(hostname 2>/dev/null || echo unknown)"
    local test_cmd
    test_cmd="$(build_test_ssh_command)"

    printf "{\n"
    printf "  \"version\": \"%s\",\n" "$(json_escape "$SCRIPT_VERSION")"
    printf "  \"timestamp\": \"%s\",\n" "$(json_escape "$REPORT_TIMESTAMP")"
    printf "  \"machine\": \"%s\",\n" "$(json_escape "$host_name")"
    printf "  \"os\": \"%s\",\n" "$(json_escape "$OS_TYPE")"
    printf "  \"mode\": \"%s\",\n" "$(json_escape "$MODE")"
    printf "  \"dry_run\": %s,\n" "$DRY_RUN"
    printf "  \"target\": {\n"
    printf "    \"host\": \"%s\",\n" "$(json_escape "$TARGET_HOST")"
    printf "    \"resolved_ip\": \"%s\",\n" "$(json_escape "$RESOLVED_IP")"
    printf "    \"ip_class\": \"%s\",\n" "$(json_escape "$IP_CLASS")"
    printf "    \"user\": \"%s\",\n" "$(json_escape "$TARGET_USER")"
    printf "    \"port\": \"%s\",\n" "$(json_escape "$TARGET_PORT")"
    printf "    \"port_status\": \"%s\",\n" "$(json_escape "$PORT_STATUS")"
    printf "    \"handshake_stage\": \"%s\",\n" "$(json_escape "$HANDSHAKE_STAGE")"
    printf "    \"verdict\": \"%s\"\n" "$(json_escape "$CONNECTION_VERDICT")"
    printf "  },\n"
    printf "  \"health_score\": %d,\n" "$HEALTH_SCORE"
    printf "  \"status\": \"%s\",\n" "$(json_escape "$HEALTH_STATUS")"
    printf "  \"counts\": { \"pass\": %d, \"warn\": %d, \"fail\": %d },\n" \
        "${#FINDINGS_PASS[@]}" "${#FINDINGS_WARN[@]}" "${#FINDINGS_FAIL[@]}"

    printf "  \"checks\": ["
    if [[ ${#HEALTH_CHECKS[@]} -gt 0 ]]; then
        printf "\n"
        local idx=0 entry sec status msg
        for entry in "${HEALTH_CHECKS[@]}"; do
            IFS=$'\x1f' read -r sec status msg <<< "$entry"
            (( idx > 0 )) && printf ",\n"
            printf "    {\"section\": \"%s\", \"status\": \"%s\", \"message\": \"%s\"}" \
                "$(json_escape "$sec")" "$(json_escape "$status")" "$(json_escape "$msg")"
            ((idx++))
        done
        printf "\n  "
    fi
    printf "],\n"

    printf "  \"root_causes\": %s,\n" "$(render_json_array "${ROOT_CAUSES[@]+"${ROOT_CAUSES[@]}"}")"
    printf "  \"fixes_applied\": %s,\n" "$(render_json_array "${FIXES_APPLIED[@]+"${FIXES_APPLIED[@]}"}")"
    printf "  \"manual_steps\": %s,\n" "$(render_json_array "${MANUAL_STEPS[@]+"${MANUAL_STEPS[@]}"}")"
    printf "  \"test_command\": \"%s\"\n" "$(json_escape "$test_cmd")"
    printf "}\n"
}

generate_health_report() {
    compute_health_metrics
    resolve_report_format

    # Always display human-readable report in terminal (unless stdout is pure JSON)
    if [[ -z "$REPORT_FILE" && "$REPORT_FORMAT" == "json" ]]; then
        render_health_report_json
    elif [[ -z "$REPORT_FILE" && "$REPORT_FORMAT" == "md" ]]; then
        render_health_report_markdown
    else
        render_health_report_text true
    fi

    if [[ -z "$REPORT_FILE" && "$NON_INTERACTIVE" == false ]]; then
        if ask_yes_no "Would you like to save this health report to a file?" "N"; then
            local default_file="./ssh-health-report-$(date +%Y%m%d_%H%M%S).md"
            REPORT_FILE="$(ask_input "Enter report file path (.txt, .md, or .json)" "$default_file")"
            REPORT_FORMAT=""
            resolve_report_format
        fi
    fi

    if [[ -n "$REPORT_FILE" ]]; then
        case "$REPORT_FORMAT" in
            json) render_health_report_json > "$REPORT_FILE" ;;
            md)   render_health_report_markdown > "$REPORT_FILE" ;;
            *)    render_health_report_text false > "$REPORT_FILE" ;;
        esac
        log_info "Saved ${REPORT_FORMAT} health report to $REPORT_FILE"
    fi
}

# ------------------------------------------------------------------------------
# Main Entrypoint
# ------------------------------------------------------------------------------
main() {
    parse_args "$@"
    setup_colors
    print_banner
    if [[ -z "$MODE" && "$NON_INTERACTIVE" == true ]]; then
        MODE="local"
    fi
    choose_mode

    if [[ "$MODE" == "local" ]]; then
        if [[ "$NON_INTERACTIVE" == true ]]; then
            if [[ -z "$TARGET_HOST" ]]; then
                log_fail "In --non-interactive --local mode, --host <host> is required."
                exit 1
            fi
            resolve_ssh_config_target
            TARGET_USER="${TARGET_USER:-root}"
            TARGET_PORT="${TARGET_PORT:-22}"
            AUTH_PREF="${AUTH_PREF:-unknown}"
        else
            gather_local_inputs
        fi
        check_local_ssh_client
        check_local_ssh_keys_and_agent
        if check_network_and_dns; then
            check_known_hosts
            run_ssh_probe
        fi
    elif [[ "$MODE" == "vps" ]]; then
        run_vps_diagnostics
    fi

    generate_health_report
}

main "$@"
