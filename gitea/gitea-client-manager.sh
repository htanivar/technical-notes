#!/usr/bin/env bash
# =============================================================================
# gitea-client-manager.sh
# Manage the SSH tunnel to Gitea (github.jaganathan.co.uk) and the local
# act_runner (host mode), so any collaborator with repo & SSH tunnel access
# can run their machine as a Gitea Actions runner.
#
# Usage: gitea-client-manager.sh <command> [target] [options]
#   setup                         Verify local SSH/runner setup & print copy-paste config snippets
#   start|stop|restart [all|tunnel|runner]
#   status
#   logs [tunnel|runner|all] [-f] [-n LINES]
#   debug
#   register <TOKEN> [NAME] [LABELS]
#   help
#
# Optional config file (shell syntax): ~/.config/gitea-client-manager.conf
#   SSH_HOST=github.jaganathan.co.uk  SSH_USER=  SSH_PORT=  SSH_KEY=
#   SSH_STRICT_HOST_KEY=accept-new
#   LOCAL_PORT=3000  REMOTE_HOST=127.0.0.1  REMOTE_PORT=3000
#   RUNNER_BIN=$HOME/bin/act_runner  RUNNER_DIR=  RUNNER_CONFIG=
# =============================================================================
set -uo pipefail

CONFIG_FILE="${GCM_CONFIG:-$HOME/.config/gitea-client-manager.conf}"
# shellcheck disable=SC1090
[ -f "$CONFIG_FILE" ] && source "$CONFIG_FILE"

SSH_HOST="${SSH_HOST:-github.jaganathan.co.uk}"       # hostname, user@host, or ssh alias
SSH_USER="${SSH_USER:-}"                              # optional SSH username (empty uses ~/.ssh/config or local user)
SSH_PORT="${SSH_PORT:-}"                              # optional SSH port (empty uses ~/.ssh/config or 22)
SSH_KEY="${SSH_KEY:-}"                                # optional path to SSH private key
SSH_CONFIG_FILE="${SSH_CONFIG_FILE:-}"                # optional alternate ssh config file (default: ~/.ssh/config)
SSH_STRICT_HOST_KEY="${SSH_STRICT_HOST_KEY:-accept-new}"
LOCAL_PORT="${LOCAL_PORT:-3000}"                      # local end of the tunnel
REMOTE_HOST="${REMOTE_HOST:-127.0.0.1}"               # target host as seen from the Gitea host
REMOTE_PORT="${REMOTE_PORT:-3000}"                    # Gitea HTTP port on the remote host

if [ -z "${RUNNER_BIN:-}" ]; then
    if [ -x "$HOME/bin/act_runner" ]; then
        RUNNER_BIN="$HOME/bin/act_runner"
    elif command -v act_runner >/dev/null 2>&1; then
        RUNNER_BIN="$(command -v act_runner)"
    else
        RUNNER_BIN="$HOME/bin/act_runner"
    fi
fi

if [ -z "${RUNNER_DIR:-}" ]; then
    if [ -f "$HOME/bin/.runner" ]; then
        RUNNER_DIR="$HOME/bin"
    elif [ -w "$(dirname "$RUNNER_BIN")" ]; then
        RUNNER_DIR="$(dirname "$RUNNER_BIN")"
    else
        RUNNER_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/gitea-client"
    fi
fi

RUNNER_CONFIG="${RUNNER_CONFIG:-}"                    # optional config.yaml path
STATE_DIR="${STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/gitea-client}"
HEALTH_WAIT="${HEALTH_WAIT:-20}"                      # seconds to wait for Gitea

TUNNEL_LOG="$STATE_DIR/tunnel.log"
RUNNER_LOG="$STATE_DIR/runner.log"
mkdir -p "$STATE_DIR"

# ---------- output helpers ---------------------------------------------------
if [ -t 1 ]; then
    R=$'\e[31m'; G=$'\e[32m'; Y=$'\e[33m'; B=$'\e[1m'; N=$'\e[0m'
else
    R=""; G=""; Y=""; B=""; N=""
fi
info() { printf '%s\n' "$*"; }
ok()   { printf '%s✅ %s%s\n' "$G" "$*" "$N"; }
warn() { printf '%s⚠️  %s%s\n' "$Y" "$*" "$N"; }
err()  { printf '%s❌ %s%s\n' "$R" "$*" "$N" >&2; }
hdr()  { printf '\n%s== %s ==%s\n' "$B" "$*" "$N"; }

# ---------- SSH helpers ------------------------------------------------------
# Resolve the actual SSH host for tunneling.
# If SSH_HOST in ~/.ssh/config is a Git-over-SSH alias using ProxyJump (e.g.
# Host github.jaganathan.co.uk -> HostName 127.0.0.1 / User git / Port 2222 /
# ProxyJump <jump>), tunnel through the jump host (port 22) directly so we
# bypass Gitea's forwarding-blocked Git SSH server and reach 127.0.0.1:3000.
resolve_ssh_endpoint() {
    RESOLVED_SSH_HOST="$SSH_HOST"
    RESOLVED_SSH_JUMP=""
    RESOLVED_VIA_PROXYJUMP=0

    if [ "${SSH_DIRECT:-0}" = "1" ] || ! command -v ssh >/dev/null 2>&1; then
        return 0
    fi

    local cfg_host="" cfg_user="" cfg_pj="" cfg_flag=()
    [ -n "$SSH_CONFIG_FILE" ] && cfg_flag=(-F "$SSH_CONFIG_FILE")
    while read -r k v; do
        case "${k,,}" in
            hostname)  cfg_host="$v" ;;
            user)      cfg_user="$v" ;;
            proxyjump) cfg_pj="$v" ;;
        esac
    done < <(ssh "${cfg_flag[@]}" -G "$SSH_HOST" 2>/dev/null)

    if [ -n "$cfg_pj" ] && [ "$cfg_pj" != "none" ]; then
        if [ "$cfg_user" = "git" ] || [ "$cfg_host" = "127.0.0.1" ] || [ "$cfg_host" = "localhost" ] || [ "$cfg_host" = "::1" ]; then
            RESOLVED_VIA_PROXYJUMP=1
            if [[ "$cfg_pj" == *,* ]]; then
                RESOLVED_SSH_JUMP="${cfg_pj%,*}"
                RESOLVED_SSH_HOST="${cfg_pj##*,}"
            else
                RESOLVED_SSH_HOST="$cfg_pj"
            fi
        fi
    fi
}

ssh_target() {
    resolve_ssh_endpoint
    if [ -n "$SSH_USER" ] && [[ "$RESOLVED_SSH_HOST" != *@* ]]; then
        printf '%s@%s' "$SSH_USER" "$RESOLVED_SSH_HOST"
    else
        printf '%s' "$RESOLVED_SSH_HOST"
    fi
}

build_ssh_args() {
    resolve_ssh_endpoint
    SSH_ARGS=(
        -o BatchMode=yes
        -o "StrictHostKeyChecking=${SSH_STRICT_HOST_KEY}"
    )
    [ -n "$SSH_CONFIG_FILE" ] && SSH_ARGS+=(-F "$SSH_CONFIG_FILE")
    [ -n "$RESOLVED_SSH_JUMP" ] && SSH_ARGS+=(-J "$RESOLVED_SSH_JUMP")
    [ -n "$SSH_PORT" ] && SSH_ARGS+=(-p "$SSH_PORT")
    if [ -n "$SSH_KEY" ]; then
        SSH_ARGS+=(-i "$SSH_KEY" -o IdentitiesOnly=yes)
    fi
}

ssh_display() {
    local target user="" host="" port="" k v note=""
    build_ssh_args
    target="$(ssh_target)"
    if command -v ssh >/dev/null 2>&1; then
        while read -r k v; do
            case "${k,,}" in
                user)     [ -z "$user" ] && user="$v" ;;
                hostname) [ -z "$host" ] && host="$v" ;;
                port)     [ -z "$port" ] && port="$v" ;;
            esac
        done < <(ssh -G "${SSH_ARGS[@]}" "$target" 2>/dev/null)
        if [ "$RESOLVED_VIA_PROXYJUMP" -eq 1 ]; then
            note=" [via ProxyJump: ${RESOLVED_SSH_HOST}]"
        fi
        printf '%s@%s:%s%s' "${user:-${USER:-user}}" "${host:-$target}" "${port:-22}" "$note"
    else
        printf '%s:%s' "$target" "${SSH_PORT:-22}"
    fi
}

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || { err "Required command not found in PATH: $1"; return 1; }
}

default_runner_name() {
    local user host
    user="${USER:-$(id -un 2>/dev/null || echo user)}"
    host="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo host)"
    printf '%s-%s' "$user" "$host"
}

# ---------- self-help & SSH config validation --------------------------------
detect_local_ssh_key() {
    local k
    for k in "$HOME/.ssh/id_ed25519" "$HOME/.ssh/id_rsa" "$HOME/.ssh/id_ecdsa"; do
        if [ -f "$k" ]; then
            printf '%s' "${k/#$HOME/\~}"
            return 0
        fi
    done
    return 1
}

has_agent_key() {
    command -v ssh-add >/dev/null 2>&1 && ssh-add -l >/dev/null 2>&1
}

ssh_config_has_host() {
    local host=$1 cfg="${SSH_CONFIG_FILE:-$HOME/.ssh/config}"
    [ -f "$cfg" ] || return 1
    awk -v h="$host" '
        tolower($1) == "host" {
            for (i = 2; i <= NF; i++) {
                if ($i == h) { found = 1; exit }
            }
        }
        END { exit(found ? 0 : 1) }
    ' "$cfg"
}

check_ssh_file_perms() {
    local f=$1 mode
    [ -f "$f" ] || return 0
    mode=$(stat -c '%a' "$f" 2>/dev/null || stat -f '%Lp' "$f" 2>/dev/null || true)
    if [ -n "$mode" ] && [ $(( 8#$mode & 022 )) -ne 0 ]; then
        err "$f has unsafe permissions ($mode); OpenSSH refuses group/world-writable config files."
        info "Fix with: chmod 600 $f"
        return 1
    fi
    return 0
}

print_ssh_config_snippet() {
    local key_path user_hint
    key_path="$(detect_local_ssh_key || true)"
    user_hint="${SSH_USER:-<YOUR_JUMP_USER>}"

    if [ -z "$key_path" ]; then
        key_path="~/.ssh/id_ed25519"
        cat <<EOF

No SSH key found in ~/.ssh/. Generate one first:
  ssh-keygen -t ed25519 -C "gitea-runner"
EOF
    fi

    cat <<EOF

Recommended ~/.ssh/config snippet (for both Git over port 2222 and the runner tunnel over port 22):
$( [ -z "$SSH_USER" ] && printf '  (Replace <YOUR_JUMP_USER> with your SSH username on github.jaganathan.co.uk, or re-run with SSH_USER=<user>)\n' )
mkdir -p ~/.ssh && chmod 700 ~/.ssh
cat <<'SSHCFG' >> ~/.ssh/config
Host gitea-jump
    HostName github.jaganathan.co.uk
    User ${user_hint}
    Port 22
    IdentityFile ${key_path}
    IdentitiesOnly yes

Host github.jaganathan.co.uk
    HostName 127.0.0.1
    User git
    Port 2222
    ProxyJump gitea-jump
    IdentityFile ${key_path}
    IdentitiesOnly yes
SSHCFG
chmod 600 ~/.ssh/config

Make sure your public key (${key_path}.pub) is authorized on:
  1. The jump server (github.jaganathan.co.uk:22) for user '${user_hint}'
  2. Your Gitea account (Settings -> SSH / GPG Keys) for git clone/push

Then verify with:
  ssh -T github.jaganathan.co.uk
  ${0##*/} setup
EOF
}

print_auth_troubleshooting() {
    local cfg="${SSH_CONFIG_FILE:-$HOME/.ssh/config}"
    if ! ssh_config_has_host "github.jaganathan.co.uk"; then
        print_ssh_config_snippet
        return 0
    fi

    build_ssh_args
    local target user="" host="" port="" key="" k v
    target="$(ssh_target)"
    while read -r k v; do
        case "${k,,}" in
            user)         [ -z "$user" ] && user="$v" ;;
            hostname)     [ -z "$host" ] && host="$v" ;;
            port)         [ -z "$port" ] && port="$v" ;;
            identityfile) [ -z "$key" ] && key="$v" ;;
        esac
    done < <(ssh "${SSH_ARGS[@]}" -G "$target" 2>/dev/null)

    local key_expanded="${key/#\~/$HOME}"
    local jump_label="${RESOLVED_SSH_HOST:-$SSH_HOST}"
    local pubkey_line=""
    [ -n "$key" ] && [ -f "${key_expanded}.pub" ] && pubkey_line="$(head -n 1 "${key_expanded}.pub" 2>/dev/null || true)"

    cat <<EOF

What to do next to fix SSH access (${user}@${host}:${port}):

  Step 1 - Check the jump-server username in ${cfg}:
    Your '${jump_label}' entry currently uses: User ${user}
    If your username on ${host} is different, test it first:
      SSH_USER=<your-jump-user> ${0##*/} setup
    Then update 'User' under 'Host ${jump_label}' in ${cfg}:
      \${EDITOR:-nano} ${cfg}

  Step 2 - Authorize your SSH public key on ${host}:${port}:
    Key being used: ${key:-<default>}
EOF
    if [ -n "$pubkey_line" ]; then
        cat <<EOF
    Option A (if password login is enabled on ${host}):
      ssh-copy-id -i ${key}.pub -p ${port:-22} ${user}@${host}
    Option B (ask the server admin to add this key to ~${user}/.ssh/authorized_keys on ${host}):
      ${pubkey_line}
    (Also add the same public key in Gitea -> Settings -> SSH / GPG Keys for git clone/push.)
EOF
    else
        cat <<EOF
    No public key file found at ${key:-~/.ssh/id_ed25519}.pub.
    Generate a key pair if needed:
      ssh-keygen -t ed25519 -C "gitea-runner"
    Then ensure IdentityFile in ${cfg} points to that private key and authorize its .pub key on ${host}.
EOF
    fi

    local other_keys=() pk
    for pk in "$HOME/.ssh/"*.pub; do
        [ -f "$pk" ] || continue
        [ "$pk" = "${key_expanded}.pub" ] && continue
        other_keys+=("${pk/#$HOME/\~}")
    done
    if [ "${#other_keys[@]}" -gt 0 ]; then
        cat <<EOF

  Step 3 - Or try another key found in ~/.ssh/ (${other_keys[*]}):
    SSH_KEY=${other_keys[0]%.pub} ${0##*/} setup
    (If that works, update IdentityFile in ${cfg} — 'IdentitiesOnly yes' only tries the configured key.)
EOF
    fi

    cat <<EOF

  Verify once updated:
    ssh -T github.jaganathan.co.uk
    ${0##*/} setup
EOF
}

print_runner_install_snippet() {
    local arch="amd64"
    case "$(uname -m 2>/dev/null || echo x86_64)" in
        aarch64|arm64) arch="arm64" ;;
        x86_64|amd64)  arch="amd64" ;;
    esac
    cat <<EOF

To install act_runner into \$HOME/bin/act_runner (Linux ${arch}):
  mkdir -p "\$HOME/bin"
  curl -fsSL "https://dl.gitea.com/act_runner/0.2.11/act_runner-0.2.11-linux-${arch}" -o "\$HOME/bin/act_runner"
  chmod +x "\$HOME/bin/act_runner"
  "\$HOME/bin/act_runner" --version
EOF
}

# Validate local ~/.ssh/config & key readiness before dialing.
# mode: "preflight" (default, blocks on hard misconfig) or "strict" (used by setup)
check_ssh_setup() {
    local mode="${1:-preflight}" cfg="${SSH_CONFIG_FILE:-$HOME/.ssh/config}"
    local issues=0

    require_cmd ssh || return 1
    check_ssh_file_perms "$cfg" || issues=1

    local raw_host="" raw_user="" raw_port="" raw_pj="" k v cfg_flag=()
    [ -n "$SSH_CONFIG_FILE" ] && cfg_flag=(-F "$SSH_CONFIG_FILE")
    while read -r k v; do
        case "${k,,}" in
            hostname)  raw_host="$v" ;;
            user)      raw_user="$v" ;;
            port)      raw_port="$v" ;;
            proxyjump) raw_pj="$v" ;;
        esac
    done < <(ssh "${cfg_flag[@]}" -G "$SSH_HOST" 2>/dev/null)

    # Hard misconfiguration: pointing directly to Gitea's port 2222 or user git without ProxyJump
    if { [ "$raw_port" = "2222" ] || [ "$raw_user" = "git" ]; } && { [ -z "$raw_pj" ] || [ "$raw_pj" = "none" ]; } && [ -z "$SSH_USER" ] && [ -z "$SSH_PORT" ]; then
        err "Your SSH config resolves '$SSH_HOST' directly to ${raw_user}@${raw_host}:${raw_port} without a ProxyJump."
        warn "Port 2222 is not exposed directly and Gitea's git SSH blocks port forwarding. Route it through the jump server on port 22."
        print_ssh_config_snippet
        return 1
    fi

    # Check if default host lacks a ~/.ssh/config entry (common for brand-new collaborators)
    if [ "$SSH_HOST" = "github.jaganathan.co.uk" ] && [ -z "$SSH_USER" ] && [ -z "$SSH_KEY" ] && ! ssh_config_has_host "github.jaganathan.co.uk"; then
        warn "No 'Host github.jaganathan.co.uk' entry found in $cfg."
        if [ "$mode" = "strict" ]; then
            print_ssh_config_snippet
            issues=1
        else
            info "Tip: run '${0##*/} setup' to view the recommended ~/.ssh/config snippet."
        fi
    fi

    # Check that at least one usable SSH key exists for the resolved tunnel target
    build_ssh_args
    local target f found_key=0 resolved_user=""
    target="$(ssh_target)"
    resolved_user=$(ssh "${SSH_ARGS[@]}" -G "$target" 2>/dev/null | awk 'tolower($1)=="user" {print $2; exit}')
    if [[ "$resolved_user" == *"<"*">"* ]]; then
        err "Placeholder username '$resolved_user' found in $cfg. Edit $cfg and replace it with your actual SSH username on github.jaganathan.co.uk."
        return 1
    fi
    if [ -n "$SSH_KEY" ]; then
        if [ -f "$SSH_KEY" ]; then
            found_key=1
        else
            err "Configured SSH_KEY not found: $SSH_KEY"
            return 1
        fi
    else
        while read -r f; do
            f="${f/#\~/$HOME}"
            [ -f "$f" ] && { found_key=1; break; }
        done < <(ssh -G "${SSH_ARGS[@]}" "$target" 2>/dev/null | awk 'tolower($1)=="identityfile"{print $2}')
        [ "$found_key" -eq 0 ] && has_agent_key && found_key=1
    fi

    if [ "$found_key" -eq 0 ]; then
        err "No usable SSH private key found for $(ssh_display) (and no keys loaded in ssh-agent)."
        print_ssh_config_snippet
        return 1
    fi

    return "$issues"
}

# ---------- process helpers --------------------------------------------------
pidfile() { echo "$STATE_DIR/$1.pid"; }

# is_running <name> <ere-pattern-in-cmdline>  (guards against recycled PIDs)
is_running() {
    local pid
    pid=$(cat "$(pidfile "$1")" 2>/dev/null) || return 1
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null || return 1
    ps -p "$pid" -o args= 2>/dev/null | grep -Eq -- "$2"
}
tunnel_running() { is_running tunnel "ssh.*-L (127\.0\.0\.1:)?${LOCAL_PORT}:"; }
runner_running() { is_running runner "act_runner"; }

stop_proc() {  # stop_proc <name> <label> <ere-pattern>
    local name=$1 label=$2 pattern=$3 pid i
    pid=$(cat "$(pidfile "$name")" 2>/dev/null || true)
    if [ -z "$pid" ] || ! is_running "$name" "$pattern"; then
        info "$label is not running."
        rm -f "$(pidfile "$name")"
        return 0
    fi
    kill "$pid" 2>/dev/null
    for i in $(seq 1 20); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.5
    done
    if kill -0 "$pid" 2>/dev/null; then
        warn "$label did not exit, sending SIGKILL."
        kill -9 "$pid" 2>/dev/null
    fi
    rm -f "$(pidfile "$name")"
    ok "$label stopped."
}

rotate_log() {  # truncate logs bigger than 5 MB
    local f=$1
    [ -f "$f" ] && [ "$(wc -c <"$f")" -gt 5242880 ] && tail -n 1000 "$f" >"$f.tmp" && mv "$f.tmp" "$f"
    return 0
}

port_open()     { (echo >"/dev/tcp/127.0.0.1/$LOCAL_PORT") >/dev/null 2>&1; }
gitea_healthy() { curl -fsS -m 3 "http://127.0.0.1:${LOCAL_PORT}/api/healthz" >/dev/null 2>&1; }

port_listener_pids() {
    local pids=""
    if command -v lsof >/dev/null 2>&1; then
        pids=$(lsof -t -nP -iTCP:"$LOCAL_PORT" -sTCP:LISTEN 2>/dev/null || true)
    fi
    if [ -z "$pids" ] && command -v ss >/dev/null 2>&1; then
        pids=$(ss -tlnp "sport = :$LOCAL_PORT" 2>/dev/null \
            | grep -oE 'pid=[0-9]+' | cut -d= -f2 || true)
    fi
    if [ -z "$pids" ] && command -v fuser >/dev/null 2>&1; then
        pids=$(fuser "${LOCAL_PORT}/tcp" 2>/dev/null | tr ' ' '\n' || true)
    fi
    printf '%s\n' "$pids" | grep -E '^[0-9]+$' | sort -u
}

# Handle LOCAL_PORT already occupied by an unmanaged process.
# Returns: 0 = port freed (proceed), 2 = Gitea already reachable (reuse), 1 = abort.
handle_port_in_use() {
    if gitea_healthy; then
        warn "Port $LOCAL_PORT is already in use by another process, and Gitea is reachable on it. Reusing existing tunnel."
        ok "Gitea is reachable."
        return 2
    fi

    warn "Port $LOCAL_PORT is already in use by another process, and Gitea is NOT reachable on 127.0.0.1:${LOCAL_PORT}."

    local pids=() pid
    while read -r pid; do
        [ -n "$pid" ] && pids+=("$pid")
    done < <(port_listener_pids)

    if [ "${#pids[@]}" -eq 0 ]; then
        err "Could not identify the process listening on port $LOCAL_PORT (it may be owned by another user/root)."
        info "Find and stop it manually:"
        info "  sudo ss -tlnp 'sport = :${LOCAL_PORT}'   # or: sudo lsof -iTCP:${LOCAL_PORT} -sTCP:LISTEN"
        info "  sudo kill <PID>"
        info "Or use a different local port:"
        info "  LOCAL_PORT=$((LOCAL_PORT + 1)) ${0##*/} start"
        return 1
    fi

    info "Process(es) listening on port $LOCAL_PORT:"
    for pid in "${pids[@]}"; do
        info "  $(ps -p "$pid" -o pid=,user=,args= 2>/dev/null || echo "PID $pid")"
    done

    if [ ! -t 0 ]; then
        err "Non-interactive shell: refusing to kill process(es) automatically."
        info "Stop it manually: kill ${pids[*]}"
        info "Or use a different local port: LOCAL_PORT=$((LOCAL_PORT + 1)) ${0##*/} start"
        return 1
    fi

    local ans=""
    printf '\nKill the process(es) above (PID: %s) to free port %s and proceed? [y/N]: ' "${pids[*]}" "$LOCAL_PORT"
    read -r ans || return 1
    case "$ans" in
        y|Y|yes|YES)
            local failed=0 i still
            for pid in "${pids[@]}"; do
                if ! kill "$pid" 2>/dev/null; then
                    err "Could not kill PID $pid (permission denied?). Try: sudo kill $pid"
                    failed=1
                fi
            done
            [ "$failed" -ne 0 ] && return 1

            for i in $(seq 1 10); do
                still=0
                for pid in "${pids[@]}"; do
                    kill -0 "$pid" 2>/dev/null && still=1
                done
                [ "$still" -eq 0 ] && break
                sleep 0.5
            done

            for pid in "${pids[@]}"; do
                if kill -0 "$pid" 2>/dev/null; then
                    warn "PID $pid did not exit on SIGTERM, sending SIGKILL."
                    if ! kill -9 "$pid" 2>/dev/null; then
                        err "Could not SIGKILL PID $pid. Try: sudo kill -9 $pid"
                        return 1
                    fi
                fi
            done

            for i in $(seq 1 6); do
                port_open || break
                sleep 0.5
            done
            if port_open; then
                err "Port $LOCAL_PORT is still in use after stopping PID(s): ${pids[*]}."
                return 1
            fi
            ok "Freed port $LOCAL_PORT. Proceeding to start SSH tunnel..."
            return 0
            ;;
        *)
            info "Exiting without killing process(es). You can use another port instead:"
            info "  LOCAL_PORT=$((LOCAL_PORT + 1)) ${0##*/} start"
            return 1
            ;;
    esac
}

wait_for_gitea() {
    local log_start="${1:-0}" i new_logs
    info "⏳ Waiting for Gitea on 127.0.0.1:${LOCAL_PORT}..."
    for i in $(seq 1 "$HEALTH_WAIT"); do
        gitea_healthy && { ok "Gitea is reachable."; return 0; }
        if [ "$log_start" -gt 0 ] && [ -f "$TUNNEL_LOG" ]; then
            new_logs="$(tail -n +"$((log_start + 1))" "$TUNNEL_LOG" 2>/dev/null || true)"
            if printf '%s\n' "$new_logs" | grep -qiE 'administratively prohibited|unknown channel type|forwarding|open failed'; then
                err "SSH server rejected TCP port forwarding:"
                printf '%s\n' "$new_logs" >&2
                warn "$(ssh_display) does not permit SSH port forwarding (-L) to ${REMOTE_HOST}:${REMOTE_PORT} (Gitea's git-only SSH server blocks tunneling). Set SSH_USER/SSH_PORT to a forwarding-enabled SSH endpoint."
                stop_proc tunnel "Tunnel" "ssh.*-L (127\.0\.0\.1:)?${LOCAL_PORT}:" >/dev/null 2>&1 || true
                return 1
            fi
            if ! tunnel_running; then
                err "Tunnel exited while waiting for Gitea:"
                printf '%s\n' "$new_logs" >&2
                rm -f "$(pidfile tunnel)"
                return 1
            fi
        fi
        sleep 1
    done
    err "Gitea not reachable through the tunnel (see: $0 debug)."
    return 1
}

# ---------- tunnel -----------------------------------------------------------
start_tunnel() {
    hdr "SSH tunnel"
    require_cmd ssh || return 1
    require_cmd curl || return 1
    if tunnel_running; then
        info "Tunnel already running (PID $(cat "$(pidfile tunnel)"))."
        wait_for_gitea
        return $?
    fi
    if port_open; then
        local port_rc=0
        handle_port_in_use || port_rc=$?
        if [ "$port_rc" -eq 2 ]; then
            return 0
        elif [ "$port_rc" -ne 0 ]; then
            return 1
        fi
    fi
    if [ -n "$SSH_KEY" ] && [ ! -f "$SSH_KEY" ]; then
        err "Configured SSH_KEY not found: $SSH_KEY"
        print_ssh_config_snippet
        return 1
    fi
    check_ssh_setup preflight || return 1
    rotate_log "$TUNNEL_LOG"
    touch "$TUNNEL_LOG"
    local log_start
    log_start=$(wc -l <"$TUNNEL_LOG")
    build_ssh_args
    local target
    target="$(ssh_target)"
    info "🔌 Opening tunnel: 127.0.0.1:${LOCAL_PORT} -> $(ssh_display) -> ${REMOTE_HOST}:${REMOTE_PORT}"
    printf '\n--- %s starting tunnel (%s) ---\n' "$(date '+%F %T')" "$(ssh_display)" >>"$TUNNEL_LOG"
    # BatchMode: fail instead of hanging on a password prompt when in background
    nohup ssh -N \
        "${SSH_ARGS[@]}" \
        -o ExitOnForwardFailure=yes \
        -o ServerAliveInterval=30 \
        -o ServerAliveCountMax=3 \
        -L "127.0.0.1:${LOCAL_PORT}:${REMOTE_HOST}:${REMOTE_PORT}" "$target" \
        >>"$TUNNEL_LOG" 2>&1 &
    echo $! >"$(pidfile tunnel)"
    sleep 1.5
    if ! tunnel_running; then
        err "Tunnel failed to start. Last log lines:"
        tail -n 10 "$TUNNEL_LOG" >&2
        if tail -n 10 "$TUNNEL_LOG" | grep -qiE 'administratively prohibited|unknown channel type|forwarding|open failed'; then
            warn "TCP port forwarding was rejected by $(ssh_display). Ensure ~/.ssh/config routes through the jump server on port 22."
        elif tail -n 10 "$TUNNEL_LOG" | grep -qiE 'permission denied|publickey|could not resolve|connection refused|timed out'; then
            warn "SSH connection/auth failed for $(ssh_display)."
        fi
        print_auth_troubleshooting
        rm -f "$(pidfile tunnel)"
        return 1
    fi
    ok "Tunnel started (PID $(cat "$(pidfile tunnel)"))."
    wait_for_gitea "$log_start"
}

stop_tunnel() { hdr "SSH tunnel"; stop_proc tunnel "Tunnel" "ssh.*-L (127\.0\.0\.1:)?${LOCAL_PORT}:"; }

# ---------- runner -----------------------------------------------------------
runner_precheck() {
    if [ ! -x "$RUNNER_BIN" ]; then
        err "act_runner not found or not executable: $RUNNER_BIN"
        print_runner_install_snippet
        return 1
    fi
    if [ ! -f "$RUNNER_DIR/.runner" ]; then
        err "No .runner file in $RUNNER_DIR."
        info "Get a runner token from Gitea (Settings -> Actions -> Runners) and run:"
        info "  ${0##*/} register <TOKEN>"
        return 1
    fi
}

start_runner() {
    hdr "act_runner"
    if runner_running; then
        info "Runner already running (PID $(cat "$(pidfile runner)"))."
        return 0
    fi
    runner_precheck || return 1
    if ! gitea_healthy; then
        warn "Gitea is not reachable on 127.0.0.1:${LOCAL_PORT}; the runner will keep retrying."
    fi
    rotate_log "$RUNNER_LOG"
    local cfg=()
    [ -n "$RUNNER_CONFIG" ] && cfg=(-c "$RUNNER_CONFIG")
    printf '\n--- %s starting runner ---\n' "$(date '+%F %T')" >>"$RUNNER_LOG"
    (
        cd "$RUNNER_DIR" || exit 1
        nohup "$RUNNER_BIN" daemon "${cfg[@]}" >>"$RUNNER_LOG" 2>&1 &
        echo $! >"$(pidfile runner)"
    )
    sleep 2
    if ! runner_running; then
        err "Runner exited right after start. Last log lines:"
        tail -n 15 "$RUNNER_LOG" >&2
        rm -f "$(pidfile runner)"
        return 1
    fi
    ok "Runner started (PID $(cat "$(pidfile runner)")). Check it shows Idle in Settings -> Actions -> Runners."
}

stop_runner() { hdr "act_runner"; stop_proc runner "Runner" "act_runner"; }

register_runner() {
    local token="${1:-}" name="${2:-$(default_runner_name)}" labels="${3:-ubuntu-latest:host,self-hosted:host}"
    [ -n "$token" ] || { err "Usage: $0 register <TOKEN> [NAME] [LABELS]"; return 1; }
    if [ ! -x "$RUNNER_BIN" ]; then
        err "act_runner not found or not executable: $RUNNER_BIN"
        print_runner_install_snippet
        return 1
    fi
    runner_running && { err "Stop the runner first: $0 stop runner"; return 1; }
    start_tunnel || return 1
    mkdir -p "$RUNNER_DIR" || { err "Cannot create RUNNER_DIR: $RUNNER_DIR"; return 1; }
    if [ -f "$RUNNER_DIR/.runner" ]; then
        local bak="$RUNNER_DIR/.runner.bak.$(date +%s)"
        cp "$RUNNER_DIR/.runner" "$bak" && rm -f "$RUNNER_DIR/.runner"
        info "Existing .runner backed up to $bak"
    fi
    local cfg=()
    [ -n "$RUNNER_CONFIG" ] && cfg=(-c "$RUNNER_CONFIG")
    hdr "Registering runner '$name' with labels: $labels"
    ( cd "$RUNNER_DIR" && "$RUNNER_BIN" "${cfg[@]}" register --no-interactive \
        --instance "http://127.0.0.1:${LOCAL_PORT}" \
        --token "$token" --name "$name" --labels "$labels" ) \
        && ok "Registered '$name' in $RUNNER_DIR. Now run: $0 start" \
        || { err "Registration failed."; return 1; }
}

# ---------- status -----------------------------------------------------------
cmd_status() {
    hdr "Status"
    if tunnel_running; then
        ok "Tunnel   running (PID $(cat "$(pidfile tunnel)"))  127.0.0.1:${LOCAL_PORT} -> $(ssh_display) -> ${REMOTE_HOST}:${REMOTE_PORT}"
    elif port_open; then
        warn "Tunnel   not managed by this script, but port $LOCAL_PORT is open (manual tunnel?)"
    else
        err "Tunnel   stopped"
    fi

    if gitea_healthy; then ok "Gitea    reachable at http://127.0.0.1:${LOCAL_PORT}"
    else err "Gitea    NOT reachable through the tunnel"; fi

    if runner_running; then
        ok "Runner   running (PID $(cat "$(pidfile runner)"))"
    else
        err "Runner   stopped"
    fi

    if [ -f "$RUNNER_DIR/.runner" ]; then
        info "Registered: yes ($RUNNER_DIR/.runner)"
    else
        warn "Registered: no .runner file in $RUNNER_DIR"
    fi
    info "Logs:      $STATE_DIR  (use: $0 logs)"
}

# ---------- logs -------------------------------------------------------------
cmd_logs() {
    local target="runner" follow=0 lines=50
    while [ $# -gt 0 ]; do
        case "$1" in
            tunnel|runner|all) target=$1 ;;
            -f|--follow) follow=1 ;;
            -n)
                [ $# -ge 2 ] || { err "-n requires a line count"; return 1; }
                lines="$2"; shift
                ;;
            *) err "Unknown logs option: $1"; return 1 ;;
        esac
        shift
    done
    local files=()
    case "$target" in
        tunnel) files=("$TUNNEL_LOG") ;;
        runner) files=("$RUNNER_LOG") ;;
        all)    files=("$TUNNEL_LOG" "$RUNNER_LOG") ;;
    esac
    touch "${files[@]}"
    if [ "$follow" -eq 1 ]; then
        tail -n "$lines" -F "${files[@]}"
    else
        tail -n "$lines" "${files[@]}"
    fi
}

# ---------- setup (self-help onboarding & prerequisite check) ----------------
cmd_setup() {
    local ready=1

    hdr "1. Local SSH config & keys"
    if check_ssh_setup strict; then
        ok "SSH config ready: $(ssh_display)"
        if [ "$RESOLVED_VIA_PROXYJUMP" -eq 1 ]; then
            info "   (Resolved jump host '${RESOLVED_SSH_HOST}' from '$SSH_HOST' ProxyJump)"
        fi
    else
        ready=0
    fi

    hdr "2. SSH jump/tunnel connectivity test"
    if command -v ssh >/dev/null 2>&1; then
        build_ssh_args
        local target ctl probe_err
        target="$(ssh_target)"
        ctl="$STATE_DIR/setup-probe.$$.sock"
        probe_err="$STATE_DIR/setup-probe.$$.err"
        rm -f "$ctl" "$probe_err"
        if ssh "${SSH_ARGS[@]}" -o ConnectTimeout=8 -N -f -M -S "$ctl" "$target" </dev/null >"$probe_err" 2>&1; then
            ok "Non-interactive SSH connection works: $(ssh_display)"
            ssh -S "$ctl" -O exit "$target" >/dev/null 2>&1 || true
            if [ "$RESOLVED_VIA_PROXYJUMP" -eq 1 ]; then
                local git_out cfg_flag=()
                [ -n "$SSH_CONFIG_FILE" ] && cfg_flag=(-F "$SSH_CONFIG_FILE")
                git_out=$(ssh "${cfg_flag[@]}" -o BatchMode=yes -o ConnectTimeout=8 -T "$SSH_HOST" </dev/null 2>&1 || true)
                if printf '%s' "$git_out" | grep -qi "successfully authenticated"; then
                    ok "Gitea Git SSH works: $(printf '%s' "$git_out" | head -n 1)"
                else
                    warn "Jump server works, but Gitea Git SSH ($SSH_HOST) did not authenticate:"
                    info "$git_out"
                    local kpub
                    kpub="$(detect_local_ssh_key || true)"
                    if [ -n "$kpub" ] && [ -f "${kpub/#\~/$HOME}.pub" ]; then
                        info "Add this public key in Gitea (Settings -> SSH / GPG Keys):"
                        info "  $(head -n 1 "${kpub/#\~/$HOME}.pub")"
                    fi
                fi
            fi
        else
            err "Could not connect via SSH to $(ssh_display):"
            cat "$probe_err"
            print_auth_troubleshooting
            ready=0
        fi
        rm -f "$ctl" "$probe_err"
    else
        err "ssh client not installed."
        ready=0
    fi

    hdr "3. act_runner binary"
    if [ -x "$RUNNER_BIN" ]; then
        ok "Found $RUNNER_BIN ($("$RUNNER_BIN" --version 2>&1 | head -n 1))"
    else
        err "act_runner not found at $RUNNER_BIN (and not in PATH)."
        print_runner_install_snippet
        ready=0
    fi

    hdr "4. Runner registration (.runner)"
    if [ -f "$RUNNER_DIR/.runner" ]; then
        ok "Runner already registered ($RUNNER_DIR/.runner)"
    else
        warn "Runner not yet registered in $RUNNER_DIR."
        cat <<EOF

To register this machine as a runner:
  1. Start the tunnel (or open Gitea in your browser):
       ${0##*/} start tunnel
  2. In Gitea, open your repo (or org) -> Settings -> Actions -> Runners -> Create new runner
     and copy the registration token.
  3. Register this machine (default name: $(default_runner_name)):
       ${0##*/} register <TOKEN>
  4. Start both tunnel and runner:
       ${0##*/} start
EOF
        ready=0
    fi

    hdr "Summary"
    if [ "$ready" -eq 1 ]; then
        ok "All prerequisites are ready! Run: ${0##*/} start"
        return 0
    else
        warn "Complete the step(s) above, then re-run: ${0##*/} setup"
        return 1
    fi
}

# ---------- debug ------------------------------------------------------------
cmd_debug() {
    hdr "1. act_runner binary"
    if [ -x "$RUNNER_BIN" ]; then
        ok "$RUNNER_BIN"
        "$RUNNER_BIN" --version 2>&1 | head -n 1
    else
        err "Missing or not executable: $RUNNER_BIN"
        print_runner_install_snippet
    fi

    hdr "2. Registration (.runner)"
    if [ -f "$RUNNER_DIR/.runner" ]; then
        ok "$RUNNER_DIR/.runner exists"
        local labels
        labels=$(tr -d '\n ' <"$RUNNER_DIR/.runner" | grep -o '"labels":\[[^]]*\]' || true)
        info "Labels: ${labels:-<none found>}"
        if echo "$labels" | grep -q 'docker://'; then
            warn "A label uses docker:// but host mode is expected. Re-register: $0 register <TOKEN>"
        fi
    else
        err "No .runner in $RUNNER_DIR (run: $0 register <TOKEN>)"
    fi
    command -v docker >/dev/null 2>&1 \
        && info "docker: installed (only used if a label contains docker://)" \
        || info "docker: not installed (fine for :host labels)"

    hdr "3. SSH config for '$(ssh_display)'"
    if ! require_cmd ssh; then
        return 1
    fi
    check_ssh_setup strict || true
    build_ssh_args
    local target
    target="$(ssh_target)"
    if [ "$RESOLVED_VIA_PROXYJUMP" -eq 1 ]; then
        info "Detected ProxyJump on '$SSH_HOST' (Git SSH); tunneling via jump host '$RESOLVED_SSH_HOST'."
    fi
    ssh -G "${SSH_ARGS[@]}" "$target" 2>/dev/null \
        | grep -iE '^(hostname|user|port|proxyjump|identityfile|identitiesonly|stricthostkeychecking) ' \
        || warn "ssh -G failed"
    local f
    while read -r f; do
        f="${f/#\~/$HOME}"
        [ -f "$f" ] && ok "key present: $f" || warn "key missing: $f"
    done < <(ssh -G "${SSH_ARGS[@]}" "$target" 2>/dev/null | awk 'tolower($1)=="identityfile"{print $2}')

    hdr "4. Non-interactive SSH tunnel auth test"
    local ctl probe_err
    ctl="$STATE_DIR/debug-probe.$$.sock"
    probe_err="$STATE_DIR/debug-probe.$$.err"
    rm -f "$ctl" "$probe_err"
    # Use -N with a temporary ControlMaster so tunnel-only accounts (no remote shell) still pass
    if ssh "${SSH_ARGS[@]}" -o ConnectTimeout=8 -N -f -M -S "$ctl" "$target" </dev/null >"$probe_err" 2>&1; then
        ok "Non-interactive SSH auth succeeded against $(ssh_display)"
        ssh -S "$ctl" -O exit "$target" >/dev/null 2>&1 || true
    else
        err "SSH key auth failed (the background tunnel cannot start without it):"
        cat "$probe_err"
        print_auth_troubleshooting
    fi
    rm -f "$ctl" "$probe_err"

    hdr "5. Tunnel and Gitea"
    tunnel_running && ok "Tunnel process running" || warn "Tunnel process not running"
    port_open && ok "Port $LOCAL_PORT is listening" || err "Port $LOCAL_PORT is not listening"
    local code
    code=$(curl -s -o /dev/null -m 4 -w '%{http_code}' "http://127.0.0.1:${LOCAL_PORT}/api/healthz" 2>/dev/null || true)
    info "GET /api/healthz -> HTTP ${code:-no response}"
    if [ "${code:-000}" != "200" ] && [ -f "$TUNNEL_LOG" ] && tail -n 20 "$TUNNEL_LOG" | grep -qiE 'administratively prohibited|unknown channel type|forwarding|open failed'; then
        warn "Recent tunnel log shows port forwarding was refused. Confirm $SSH_HOST allows TCP forwarding to ${REMOTE_HOST}:${REMOTE_PORT}."
    fi

    hdr "6. Runner process"
    runner_running && ok "Runner running (PID $(cat "$(pidfile runner)"))" || err "Runner not running"

    hdr "7. Recent logs"
    info "--- tunnel.log (last 10) ---"; tail -n 10 "$TUNNEL_LOG" 2>/dev/null || info "(empty)"
    info "--- runner.log (last 15) ---"; tail -n 15 "$RUNNER_LOG" 2>/dev/null || info "(empty)"
}

# ---------- dispatch ---------------------------------------------------------
usage() {
    cat <<EOF
Usage: ${0##*/} <command> [target] [options]

Commands:
  setup                         Check local ~/.ssh/config, SSH auth, act_runner & print setup snippets
  start   [all|tunnel|runner]   Start (default: all; tunnel first, runner after Gitea answers)
  stop    [all|tunnel|runner]   Stop (default: all; runner first, then tunnel)
  restart [all|tunnel|runner]   Stop then start
  status                        Show tunnel, Gitea and runner state
  logs    [tunnel|runner|all] [-f] [-n LINES]
                                Show logs (default: runner, last 50 lines)
  debug                         Run full diagnostics (binary, labels, SSH, port, health, logs)
  register <TOKEN> [NAME] [LABELS]
                                Register the runner (default name: $(default_runner_name))
  help                          Show this help

Quick start for repo collaborators:
  1. Run: ${0##*/} setup
     (Checks your ~/.ssh/config, SSH keys, and act_runner; prints copy-paste snippets for anything missing.)
  2. Get a registration token from Gitea (Settings -> Actions -> Runners -> Create new runner).
  3. Run: ${0##*/} register <TOKEN>
  4. Run: ${0##*/} start

Current settings:
  SSH_TARGET=$(ssh_display)  SSH_KEY=${SSH_KEY:-<default>}  STRICT_HOST_KEY=$SSH_STRICT_HOST_KEY
  TUNNEL=127.0.0.1:$LOCAL_PORT -> $REMOTE_HOST:$REMOTE_PORT
  RUNNER_BIN=$RUNNER_BIN  RUNNER_DIR=$RUNNER_DIR
  STATE_DIR=$STATE_DIR
Override via env vars or $CONFIG_FILE
EOF
}

do_start() {
    case "${1:-all}" in
        tunnel) start_tunnel ;;
        runner) start_runner ;;
        all)    start_tunnel && start_runner ;;
        *) err "Unknown target: $1"; return 1 ;;
    esac
}
do_stop() {
    case "${1:-all}" in
        tunnel) stop_tunnel ;;
        runner) stop_runner ;;
        all)    stop_runner; stop_tunnel ;;
        *) err "Unknown target: $1"; return 1 ;;
    esac
}

cmd="${1:-help}"; shift || true
case "$cmd" in
    setup|check) cmd_setup ;;
    start)       do_start "${1:-all}" ;;
    stop)        do_stop "${1:-all}" ;;
    restart)     do_stop "${1:-all}"; do_start "${1:-all}" ;;
    status)      cmd_status ;;
    logs)        cmd_logs "$@" ;;
    debug)       cmd_debug ;;
    register)    register_runner "$@" ;;
    help|-h|--help) usage ;;
    *) err "Unknown command: $cmd"; usage; exit 1 ;;
esac
