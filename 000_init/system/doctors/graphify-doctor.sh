#!/usr/bin/env bash
#
# graphify-doctor.sh - Diagnose, repair and report on a Graphify setup for ONE repo
#                      (companion to graphify-setup.sh; standalone, nothing is sourced)
#
# Usage:
#   graphify-doctor.sh [-C DIR] [OPTIONS]
#
# Default run is READ-ONLY: it checks everything, prints findings, and writes a
# Markdown health report. Add --fix to repair what it can.
#
# Options:
#   -C, --dir DIR       Repo to check (default: current directory)
#   --fix               Apply automatic, reversible fixes (backups are always taken):
#                         * install missing Python deps into graphify's own env
#                           (watchdog for `graphify watch`, gemini/sql extras)
#                         * remove stale locks, tighten .env permissions/.gitignore
#                         * restore the newest valid graph backup if graph.json is corrupt
#                         * repair the Antigravity MCP entry and .agent -> .agents link
#                         * add ~/.local/bin to your shell rc if graphify isn't on PATH
#                         * patch graphify-setup.sh (watchdog classification + installer)
#   -y, --yes           Don't ask before editing your shell rc file (with --fix)
#   --no-patch          With --fix: do not modify graphify-setup.sh
#   --online            Validate the Gemini API key with one request to Google
#   --smoke             Start `graphify watch` on an empty temp dir for ~6s as a live test
#   --setup PATH        Path to graphify-setup.sh (default: next to this script / in PATH)
#   --log FILE          Also analyse this extra log file (e.g. one copied from another box)
#   --logs N            How many recent graphify-setup logs to analyse (default: 10)
#   --backend NAME      Extraction backend to check for (default: gemini; env GFY_BACKEND)
#   --report FILE       Write the Markdown report here (default: state dir)
#   --no-report         Don't write a report file
#   --print-report      Print the Markdown report to stdout when done
#   -h, --help          Show this help
#   --version           Show version
#
# Report:  ~/.local/state/graphify/<repo>-<hash>/reports/doctor-<timestamp>.md
#          (doctor-latest.md always points at the newest one)
#
# Exit codes: 0 healthy | 1 failures remain | 2 usage | 3 warnings only
#

set -uo pipefail
shopt -u patsub_replacement 2>/dev/null || true

readonly DOCTOR_VERSION="1.0.0"
readonly EX_OK=0 EX_FAIL=1 EX_USAGE=2 EX_WARN=3

GFY_ORIG_PATH="$PATH"   # the user's real shell PATH, before we extend it
export PATH="$HOME/.local/bin:$HOME/.cargo/bin:$HOME/.pyenv/shims:$PATH"

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SELF="$SELF_DIR/$(basename "${BASH_SOURCE[0]}")"

# ============================================================================
# Configuration
# ============================================================================
GRAPHIFY_OUT="${GRAPHIFY_OUT:-graphify-out}"
GRAPH_FILE="$GRAPHIFY_OUT/graph.json"
BACKEND="${GFY_BACKEND:-gemini}"
MCP_CONFIG_FILE="$HOME/.gemini/antigravity/mcp_config.json"
declare -a GFY_PKG_SPECS=("graphifyy[gemini,sql]" "graphifyy[gemini]" "graphifyy")

PROJECT_DIR="."
DO_FIX=0; ASSUME_YES=0; ONLINE=0; SMOKE=0; NO_PATCH=0
NO_REPORT=0; PRINT_REPORT=0; REPORT_FILE=""
SETUP_SCRIPT=""; EXTRA_LOG=""; LOG_COUNT=10

GFY_STATE_DIR=""; GFY_LOG_DIR=""; GFY_BACKUP_DIR=""; REPORT_DIR=""

# discovered facts
GFY_BIN=""; GFY_PY=""; GFY_METHOD=""; GFY_VER=""; HELP_ALL=""; HELP_EXTRACT=""
GRAPH_VALID=0

# findings: status category name detail fixid hint
declare -a R_S=() R_C=() R_N=() R_D=() R_F=() R_H=()
declare -a B_S=() B_C=() B_N=() B_D=() B_F=() B_H=()      # "before" snapshot (--fix)
declare -a M_K=() M_V=()                                  # graph metrics
declare -a RUN_ROWS=() SIG_ROWS=() FIX_LOG=()
declare -a TMP_FILES=() TMP_DIRS=()
CUR_SECTION=""; QUIET=0; HIST_NOTE=""

# ============================================================================
# Colours / output
# ============================================================================
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    RED=$'\033[0;31m'; GREEN=$'\033[0;32m'; YELLOW=$'\033[1;33m'
    BLUE=$'\033[0;34m'; CYAN=$'\033[0;36m'; BOLD=$'\033[1m'; DIM=$'\033[2m'; NC=$'\033[0m'
else
    RED=""; GREEN=""; YELLOW=""; BLUE=""; CYAN=""; BOLD=""; DIM=""; NC=""
fi

have() { command -v "$1" >/dev/null 2>&1; }
say()  { printf '%s\n' "$*"; }
note() { printf '%s[doctor]%s %s\n' "$BLUE" "$NC" "$*" >&2; }
die()  { local c=$1; shift; printf '%s[ERROR]%s %s\n' "$RED" "$NC" "$*" >&2; exit "$c"; }

cleanup() {
    local f d
    for f in ${TMP_FILES[@]+"${TMP_FILES[@]}"}; do rm -f -- "$f" 2>/dev/null || true; done
    for d in ${TMP_DIRS[@]+"${TMP_DIRS[@]}"};  do rm -rf -- "$d" 2>/dev/null || true; done
}
trap cleanup EXIT
trap 'printf "\n" >&2; exit 130' INT TERM

mktmp() { local t; t=$(mktemp "${TMPDIR:-/tmp}/graphify-doctor.XXXXXX") || return 1; TMP_FILES+=("$t"); printf '%s' "$t"; }

run_to() { local t=$1; shift; if have timeout; then timeout -k 3 "$t" "$@"; else "$@"; fi; }

ago() {
    local s=$1
    if   (( s < 90 ));     then echo "${s}s"
    elif (( s < 5400 ));   then echo "$(( s / 60 ))m"
    elif (( s < 172800 )); then echo "$(( s / 3600 ))h"
    else echo "$(( s / 86400 ))d"; fi
}
file_mode()  { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null; }
file_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null; }
human_size() { if have numfmt; then wc -c < "$1" | numfmt --to=si --suffix=B; else echo "$(wc -c < "$1") bytes"; fi; }

# ---- finding recorder ------------------------------------------------------
# usage: add STATUS NAME DETAIL [FIXID] [HINT]      STATUS = PASS|WARN|FAIL|INFO
add() {
    R_S+=("$1"); R_C+=("$CUR_SECTION"); R_N+=("$2"); R_D+=("$3"); R_F+=("${4:-}"); R_H+=("${5:-}")
    (( QUIET )) && return 0
    local sym col
    case "$1" in
        PASS) sym="✔"; col="$GREEN" ;;
        WARN) sym="▲"; col="$YELLOW" ;;
        FAIL) sym="✘"; col="$RED" ;;
        *)    sym="•"; col="$BLUE" ;;
    esac
    printf '  %s%s%s %-22s %s\n' "$col" "$sym" "$NC" "$2" "$3"
}
section() { CUR_SECTION="$1"; (( QUIET )) || printf '\n%s%s%s\n' "$BOLD" "$1" "$NC"; }
metric()  { M_K+=("$1"); M_V+=("$2"); }

count_status() { # echo count of status $1 in R_S
    local i n=0
    for ((i = 0; i < ${#R_S[@]}; i++)); do [[ "${R_S[$i]}" == "$1" ]] && n=$((n + 1)); done
    echo "$n"
}

# ============================================================================
# Shared helpers
# ============================================================================
json_valid() {
    local f="$1"
    [[ -s "$f" ]] || return 1
    if have python3; then python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$f" >/dev/null 2>&1
    elif have jq; then jq -e . "$f" >/dev/null 2>&1
    else return 0; fi
}

graph_nodes() { # echo node count of a graph file, or 0
    local f="$1" n=""
    if have jq; then n=$(jq -r '(.nodes // []) | length' "$f" 2>/dev/null)
    elif have python3; then n=$(python3 -c 'import json,sys;print(len(json.load(open(sys.argv[1])).get("nodes") or []))' "$f" 2>/dev/null); fi
    echo "${n:-0}"
}

latest_valid_backup() {
    local f
    [[ -d "$GFY_BACKUP_DIR" ]] || return 1
    while IFS= read -r f; do
        [[ -n "$f" ]] || continue
        if json_valid "$f" && (( $(graph_nodes "$f") > 0 )); then printf '%s' "$f"; return 0; fi
    done < <(ls -1t "$GFY_BACKUP_DIR"/graph-*.json 2>/dev/null)
    return 1
}

read_env_key() { # same lookup rules as graphify-setup.sh
    local f="$1" line
    [[ -r "$f" ]] || return 1
    line=$(grep -E '^[[:space:]]*(export[[:space:]]+)?(GEMINI_API_KEY|GOOGLE_API_KEY)=' "$f" 2>/dev/null | head -n 1 || true)
    [[ -n "$line" ]] || return 1
    line="${line#*=}"; line="${line%$'\r'}"
    line=$(printf '%s' "$line" | sed -E "s/^[[:space:]\"']+//; s/[[:space:]\"']+\$//")
    [[ -n "$line" ]] || return 1
    printf '%s' "$line"
}

mask_key() { local k="$1"; if (( ${#k} > 10 )); then printf '%s…%s (%d chars)' "${k:0:4}" "${k: -2}" "${#k}"; else printf '(%d chars)' "${#k}"; fi; }

in_git() { have git && git rev-parse --is-inside-work-tree >/dev/null 2>&1; }

# ============================================================================
# Embedded Python helpers
# ============================================================================
read -r -d '' PY_DEPS <<'PY' || true
import re, sys
from importlib import metadata as m
try:
    reqs = m.requires("graphifyy") or []
except m.PackageNotFoundError:
    print("NOPKG"); sys.exit(0)
for r in reqs:
    mm = re.search(r'extra\s*==\s*["\']([^"\']+)["\']', r)
    extra = mm.group(1) if mm else "-"
    if extra == "-" and ";" in r:      # environment-marker deps: can't judge here
        continue
    name = re.split(r'[\s;<>=!~\[(]', r.strip(), 1)[0]
    try:
        m.version(name); ok = 1
    except m.PackageNotFoundError:
        ok = 0
    print("%s\t%s\t%d" % (extra, name, ok))
PY

read -r -d '' PY_GRAPH <<'PY' || true
import json, sys
from collections import Counter
d = json.load(open(sys.argv[1]))
nodes = [n for n in (d.get("nodes") or []) if isinstance(n, dict)]
edges = [e for e in (d.get("edges") or d.get("links") or []) if isinstance(e, dict)]
ids = {n["id"] for n in nodes if "id" in n}
deg = Counter(); matched = 0; dangling = 0
for e in edges:
    s, t = e.get("source"), e.get("target")
    if s in ids and t in ids: matched += 1
    else: dangling += 1
    deg[s] += 1; deg[t] += 1
if edges and matched == 0:
    dangling = "NA"   # edge format not id-based; don't guess
isolated = sum(1 for i in ids if deg.get(i, 0) == 0)
if isinstance(d.get("communities"), list):
    comms = len(d["communities"])
else:
    comms = len({n.get("community") for n in nodes if n.get("community") is not None})
kinds = Counter((n.get("file_type") or n.get("type") or n.get("kind") or "?") for n in nodes)
print("nodes=%d" % len(nodes)); print("edges=%d" % len(edges))
print("communities=%d" % comms); print("isolated=%d" % isolated)
print("dangling=%s" % dangling); print("duplicate_ids=%d" % (len(nodes) - len(ids)))
print("kinds=" + ",".join("%s:%d" % kv for kv in kinds.most_common(5)))
PY

read -r -d '' PY_PATCH <<'PY' || true
import sys
path, mode = sys.argv[1], sys.argv[2]
PATCHES = [
 ("classify",
  "classify_failure: recognise 'watchdog not installed' as a missing dependency (was 'unknown' -> 5 pointless retries)",
  'tree_sitter_sql not installed|No module named"',
  'tree_sitter_sql not installed|watchdog not installed|No module named"'),
 ("uv",
  "installer (uv): install graphify together with watchdog",
  'if uv tool install "$s" --force; then',
  'if uv tool install "$s" --with watchdog --force; then'),
 ("uv-msg",
  "installer (uv): log message mentions watchdog",
  'info "uv tool install \\"$s\\" --force"',
  'info "uv tool install \\"$s\\" --with watchdog --force"'),
 ("pipx",
  "installer (pipx): inject watchdog after install",
  'if pipx install "$s" --force; then',
  'if pipx install "$s" --force && pipx inject --force graphifyy watchdog; then'),
 ("pip",
  "installer (pip): install watchdog alongside graphify",
  'if python3 -m pip install --user "$s"; then',
  'if python3 -m pip install --user "$s" watchdog; then'),
]
src = open(path, encoding="utf-8").read()
out = src
for pid, desc, old, new in PATCHES:
    if new in out:
        state = "ok"
    elif out.count(old) == 1:
        state = "needed"
        if mode == "apply":
            out = out.replace(old, new); state = "patched"
    else:
        state = "nomatch"
    print("%s\t%s\t%s" % (pid, state, desc))
if mode == "apply" and out != src:
    open(sys.argv[3], "w", encoding="utf-8").write(out)
PY

read -r -d '' PY_MCP <<'PY' || true
import json, os, sys
cfg_path, graph = sys.argv[1], sys.argv[2]
cfg = json.load(open(cfg_path)) if os.path.isfile(cfg_path) else {}
cfg.setdefault("mcpServers", {})["graphify"] = {
    "command": "uv",
    "args": ["run", "--with", "graphifyy", "--with", "mcp", "-m", "graphify.serve", graph],
}
print(json.dumps(cfg, indent=2))
PY

read -r -d '' PY_MCP_GET <<'PY' || true
import json, sys
try:
    s = json.load(open(sys.argv[1])).get("mcpServers", {}).get("graphify")
except Exception:
    sys.exit(0)
if s:
    print(s.get("command", "")); print((s.get("args") or [""])[-1])
PY

# ============================================================================
# CHECKS
# ============================================================================
check_system() {
    section "System"
    add INFO "host" "$(uname -sr) / $(uname -m)"
    add INFO "shell" "bash $BASH_VERSION"
    if have python3; then
        local pv; pv=$(python3 -c 'import sys;print("%d.%d.%d" % sys.version_info[:3])' 2>&1)
        if python3 -c 'import sys;sys.exit(0 if sys.version_info >= (3, 9) else 1)' 2>/dev/null; then
            add PASS "python3" "$pv"
        else
            add FAIL "python3" "$pv (graphify needs >= 3.9)" "" "Install a newer Python, e.g.: uv python install 3.12"
        fi
    else
        add FAIL "python3" "not found" "" "Install Python 3.9+ (apt install python3 / brew install python)"
    fi
    if have uv; then add PASS "uv" "$(uv --version 2>&1)"
    else add WARN "uv" "not found (preferred installer; the MCP server command runs 'uv run')" "" "curl -LsSf https://astral.sh/uv/install.sh | sh"; fi
    have pipx && add INFO "pipx" "$(pipx --version 2>&1)"
    if have jq; then add PASS "jq" "$(jq --version 2>&1)"
    elif have python3; then add INFO "jq" "not installed (python3 fallback is used)"
    else add WARN "jq" "not installed and no python3 fallback" "" "apt install jq"; fi
    have git  && add INFO "git"  "$(git --version 2>&1)"
    have curl || add INFO "curl" "not installed (only needed for --online)"
    have timeout || add INFO "timeout" "not installed (--smoke is skipped)"
    local avail
    avail=$(df -Pk . 2>/dev/null | awk 'NR==2 {print int($4/1024)}')
    if [[ -n "$avail" ]]; then
        if (( avail < 200 )); then add WARN "disk space" "${avail} MB free in repo filesystem" "" "Free up disk space; graph builds write caches and backups"
        else add PASS "disk space" "${avail} MB free"; fi
    fi
}

find_graphify_python() {
    GFY_PY=""
    local shebang interp cmd="" p
    local -a parts=()
    shebang=$(head -n 1 "$GFY_BIN" 2>/dev/null | tr -d '\r\0' || true)
    if [[ "$shebang" == '#!'* ]]; then
        interp="${shebang#\#!}"
        read -ra parts <<<"$interp"
        if [[ "${parts[0]:-}" == */env ]]; then
            for p in "${parts[@]:1}"; do [[ "$p" == -* ]] || { cmd="$p"; break; }; done
        else
            cmd="${parts[0]:-}"
        fi
        [[ -n "$cmd" && ! -x "$cmd" ]] && cmd=$(command -v "$cmd" 2>/dev/null || true)
    fi
    if [[ -n "$cmd" ]] && "$cmd" -c 'import sys' >/dev/null 2>&1; then GFY_PY="$cmd"
    elif have python3; then GFY_PY="python3"; fi

    # install method
    GFY_METHOD="pip"
    local uvdir="" pxdir=""
    have uv   && uvdir=$(uv tool dir 2>/dev/null || true)
    have pipx && pxdir=$(pipx environment --value PIPX_LOCAL_VENVS 2>/dev/null || true)
    case "$GFY_PY" in
        */uv/tools/*) GFY_METHOD="uv" ;;
        */pipx/venvs/*) GFY_METHOD="pipx" ;;
        *)
            if   [[ -n "$uvdir" && "$GFY_PY" == "$uvdir"/* ]]; then GFY_METHOD="uv"
            elif [[ -n "$pxdir" && "$GFY_PY" == "$pxdir"/* ]]; then GFY_METHOD="pipx"; fi ;;
    esac
}

load_extract_help() {
    HELP_EXTRACT=$(awk '
        /^  extract <path>/ { on = 1; next }
        on && /^  [a-z]/    { exit }
        on                  { print }' <<<"$HELP_ALL" || true)
    [[ -n "$HELP_EXTRACT" ]] || HELP_EXTRACT=$(run_to 20 graphify extract --help 2>&1 || true)
}
help_has() { grep -qE -- "(^|[[:space:],])$1([[:space:]=,]|$)" <<<"$HELP_ALL"$'\n'"$HELP_EXTRACT"; }

check_install() {
    section "Graphify installation"
    GFY_BIN=$(command -v graphify 2>/dev/null || true)
    if [[ -z "$GFY_BIN" ]]; then
        add FAIL "graphify" "not found in PATH" install "uv tool install \"graphifyy[gemini,sql]\" --with watchdog"
        GFY_PY=""; return
    fi
    local real; real=$(readlink -f "$GFY_BIN" 2>/dev/null || echo "$GFY_BIN")
    add PASS "graphify binary" "$GFY_BIN"
    find_graphify_python
    GFY_VER=$("$GFY_PY" -c 'from importlib import metadata as m;print(m.version("graphifyy"))' 2>/dev/null || true)
    [[ -n "$GFY_VER" ]] || GFY_VER=$(run_to 10 graphify --version 2>&1 | head -n 1 | grep -E '^[0-9]' || true)
    add INFO "version" "${GFY_VER:-unknown}"
    add INFO "install method" "$GFY_METHOD"
    add INFO "graphify python" "${GFY_PY:-unknown}"
    [[ "$real" != "$GFY_BIN" ]] && add INFO "resolved path" "$real"

    local hrc=0
    HELP_ALL=$(run_to 30 graphify --help 2>&1) || hrc=$?
    if (( hrc != 0 )) && ! grep -qiE '^usage|^graphify' <<<"$HELP_ALL"; then
        local first; first=$(head -n 1 <<<"$HELP_ALL")
        add FAIL "graphify --help" "failed (exit $hrc): ${first:-no output}" install "Reinstall: uv tool install \"graphifyy[gemini,sql]\" --with watchdog --force"
        return
    fi
    add PASS "graphify --help" "responds"
    load_extract_help

    local sub
    for sub in extract watch query; do
        if grep -qE "(^|[[:space:]])${sub}([[:space:]]|$)" <<<"$HELP_ALL"; then add PASS "command: $sub" "available"
        else add WARN "command: $sub" "not listed in graphify --help (version $GFY_VER)" "" "Upgrade: uv tool upgrade graphifyy"; fi
    done
    local fl
    for fl in --backend --force; do
        if help_has "$fl"; then add PASS "extract $fl" "supported"
        else add FAIL "extract $fl" "required by graphify-setup.sh but not listed" "" "Upgrade graphify: uv tool upgrade graphifyy"; fi
    done
    local opt="" avail=""
    for fl in --incremental --token-budget --code-only --allow-partial --watch; do
        if help_has "$fl"; then avail+="$fl "; else opt+="$fl "; fi
    done
    add INFO "optional flags" "present: ${avail:-none} | absent: ${opt:-none}"
}

check_deps() {
    section "Python dependencies (inside graphify's environment)"
    [[ -n "$GFY_PY" && -n "$GFY_BIN" ]] || { add INFO "dependencies" "skipped (graphify not installed)"; return; }

    # watchdog: required by `graphify watch` but not pulled in by the extras
    # test a real import: that is exactly what `graphify watch` does at startup
    if "$GFY_PY" -c 'import watchdog' >/dev/null 2>&1; then
        add PASS "watchdog" "importable, $("$GFY_PY" -c 'from importlib import metadata as m;print("v" + m.version("watchdog"))' 2>/dev/null || echo "version n/a") (needed by 'graphify watch')"
    else
        add FAIL "watchdog" "NOT installed in $GFY_PY — 'graphify watch' exits immediately with: error: watchdog not installed" install \
            "$(fix_hint_watchdog)"
    fi

    local out line extra name okf
    local -a miss_gemini=() miss_sql=() miss_core=() miss_other=()
    out=$("$GFY_PY" -c "$PY_DEPS" 2>/dev/null || true)
    if [[ "$out" == NOPKG* || -z "$out" ]]; then
        add INFO "package metadata" "could not read 'graphifyy' metadata (skipping extras check)"
        return
    fi
    while IFS=$'\t' read -r extra name okf; do
        [[ -n "$name" && "$okf" == 0 ]] || continue
        case "$extra" in
            gemini) miss_gemini+=("$name") ;;
            sql)    miss_sql+=("$name") ;;
            -)      miss_core+=("$name") ;;
            *)      : ;;   # unrelated extras
        esac
    done <<<"$out"

    if (( ${#miss_core[@]} )); then
        add FAIL "core packages" "missing: ${miss_core[*]}" install "uv tool install \"graphifyy[gemini,sql]\" --with watchdog --force"
    else add PASS "core packages" "all present"; fi
    if (( ${#miss_gemini[@]} )); then
        local st=WARN; [[ "$BACKEND" == gemini ]] && st=FAIL
        add "$st" "gemini extra" "missing: ${miss_gemini[*]}" install "uv tool install \"graphifyy[gemini,sql]\" --with watchdog --force"
    else add PASS "gemini extra" "installed"; fi
    if (( ${#miss_sql[@]} )); then
        add WARN "sql extra" "missing: ${miss_sql[*]} (.sql files won't be parsed)" install "uv tool install \"graphifyy[gemini,sql]\" --with watchdog --force"
    else add PASS "sql extra" "installed"; fi
}

fix_hint_watchdog() {
    case "${GFY_METHOD:-uv}" in
        uv)   echo "uv tool install \"graphifyy[gemini,sql]\" --with watchdog --force" ;;
        pipx) echo "pipx inject graphifyy watchdog" ;;
        *)    echo "${GFY_PY:-python3} -m pip install watchdog" ;;
    esac
}

check_path() {
    section "Shell PATH"
    [[ -n "$GFY_BIN" ]] || { add INFO "PATH" "skipped (graphify not installed)"; return; }
    local bindir; bindir=$(dirname "$GFY_BIN")
    if [[ ":$GFY_ORIG_PATH:" == *":$bindir:"* ]]; then
        add PASS "graphify on PATH" "$bindir is in your shell PATH"
    else
        add WARN "graphify on PATH" "$bindir is NOT in your shell's PATH (only found because this tool extends PATH)" path \
            "echo 'export PATH=\"$bindir:\$PATH\"' >> ~/.bashrc  # then restart the shell"
    fi
}

check_setup_script() {
    section "graphify-setup.sh"
    local s="$SETUP_SCRIPT"
    if [[ -z "$s" || ! -f "$s" ]]; then
        add INFO "setup script" "not found (looked next to doctor and in PATH); pass --setup PATH to check it"
        return
    fi
    add INFO "location" "$s"
    local problems=0
    if [[ -x "$s" ]]; then add PASS "executable" "yes"
    else add WARN "executable" "missing +x" setup "chmod +x $s"; problems=1; fi
    if grep -q $'\r' "$s" 2>/dev/null; then
        add FAIL "line endings" "CRLF found (bash will choke on it)" setup "sed -i 's/\\r\$//' $s"; problems=1
    else add PASS "line endings" "LF"; fi
    local syn; syn=$(bash -n "$s" 2>&1) && add PASS "bash syntax" "ok" || add FAIL "bash syntax" "$(head -n 1 <<<"$syn")"

    if have python3; then
        local out pid state desc needed=0 nomatch=0 list=""
        out=$(python3 -c "$PY_PATCH" "$s" check 2>/dev/null || true)
        while IFS=$'\t' read -r pid state desc; do
            [[ -n "$pid" ]] || continue
            case "$state" in
                needed)  needed=$((needed + 1)); list+="[$pid] "; ;;
                nomatch) nomatch=$((nomatch + 1)) ;;
            esac
        done <<<"$out"
        if (( needed )); then
            local fid="setup"; (( NO_PATCH )) && fid=""
            add WARN "watchdog handling" "script predates the watchdog fix: $needed patch(es) pending $list" "$fid" \
                "Run: $SELF --fix   (or apply manually; see report)"
        else
            add PASS "watchdog handling" "script already handles missing watchdog"
        fi
        (( nomatch )) && add INFO "patch coverage" "$nomatch known pattern(s) not found — script was customised; check manually"
    else
        add INFO "patch check" "skipped (python3 missing)"
    fi
}

check_api_key() {
    section "API key ($BACKEND)"
    if [[ "$BACKEND" != gemini ]]; then add INFO "api key" "backend '$BACKEND': key check skipped"; return; fi
    local key="" src="" f
    if   [[ -n "${GEMINI_API_KEY:-}" ]]; then key="$GEMINI_API_KEY"; src="env GEMINI_API_KEY"
    elif [[ -n "${GOOGLE_API_KEY:-}" ]]; then key="$GOOGLE_API_KEY"; src="env GOOGLE_API_KEY"
    else
        for f in ".env" "$HOME/.env"; do
            if key=$(read_env_key "$f"); then src="$f"; break; fi
            key=""
        done
    fi
    if [[ -z "$key" ]]; then
        add FAIL "api key" "not found in env, ./.env or ~/.env (use --code-only to run without one)" "" \
            "Get a key at https://aistudio.google.com/app/apikey then: echo 'GEMINI_API_KEY=\"...\"' >> .env && chmod 600 .env"
        return
    fi
    add PASS "api key" "found via $src: $(mask_key "$key")"
    if [[ ! "$key" =~ ^AIza[0-9A-Za-z_-]{35}$ ]]; then
        add WARN "key format" "doesn't look like a Google AI Studio key (expected AIza… 39 chars) — wrong/placeholder key?" "" "Re-create at https://aistudio.google.com/app/apikey"
    fi

    # .env hygiene
    local envf=""
    [[ "$src" == .env || "$src" == "$HOME/.env" ]] && envf="$src"
    if [[ -n "$envf" ]]; then
        local mode; mode=$(file_mode "$envf")
        if [[ -n "$mode" && "$mode" =~ [0-7][0-7][0-7]$ ]] && (( (8#${mode: -3}) & 8#077 )); then
            add WARN "$envf perms" "mode $mode — readable by other users" env "chmod 600 $envf"
        else add PASS "$envf perms" "mode ${mode:-?}"; fi
    fi
    if [[ -f .env ]] && in_git; then
        if git ls-files --error-unmatch .env >/dev/null 2>&1; then
            add FAIL ".env in git" ".env is TRACKED by git — your key may be exposed" "" \
                "git rm --cached .env && echo .env >> .gitignore; then ROTATE the key and purge history if pushed"
        elif git check-ignore -q .env 2>/dev/null; then add PASS ".env ignored" "covered by .gitignore"
        else add WARN ".env ignored" ".env is not git-ignored (risk of committing the key)" env "echo .env >> .gitignore"; fi
    fi

    if (( ONLINE )); then
        if ! have curl; then add WARN "key validation" "curl missing; cannot validate online"
        else
            local code
            code=$(curl -s -o /dev/null -m 15 -w '%{http_code}' -H "x-goog-api-key: $key" \
                   "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1" 2>/dev/null || true)
            case "$code" in
                200) add PASS "key validation" "accepted by Google (HTTP 200)" ;;
                400|401|403) add FAIL "key validation" "rejected by Google (HTTP $code): invalid, expired or API disabled" "" "Create a fresh key: https://aistudio.google.com/app/apikey" ;;
                429) add WARN "key validation" "key valid but rate-limited right now (HTTP 429)" ;;
                000|"") add WARN "key validation" "could not reach generativelanguage.googleapis.com (network/proxy?)" ;;
                *)   add WARN "key validation" "unexpected HTTP $code" ;;
            esac
        fi
    else
        add INFO "key validation" "not tested (use --online for a live check)"
    fi
}

check_graph() {
    section "Knowledge graph"
    GRAPH_VALID=0
    local bk; bk=$(latest_valid_backup || true)
    if [[ ! -f "$GRAPH_FILE" ]]; then
        local fid=""; [[ -n "$bk" ]] && fid="restore"
        add FAIL "graph.json" "not found at $PWD/$GRAPH_FILE${bk:+ (valid backup available)}" "$fid" "Build it: graphify-setup.sh --update   (add --code-only if you have no API key)"
        return
    fi
    if ! json_valid "$GRAPH_FILE"; then
        local fid=""; [[ -n "$bk" ]] && fid="restore"
        add FAIL "graph.json" "CORRUPT / unparsable JSON${bk:+ (valid backup available)}" "$fid" "Rebuild: graphify-setup.sh --rebuild"
        return
    fi
    GRAPH_VALID=1
    local mt age; mt=$(file_mtime "$GRAPH_FILE" || echo 0); age=$(( $(date +%s) - mt ))
    add PASS "graph.json" "valid JSON, $(human_size "$GRAPH_FILE"), updated $(ago "$age") ago"
    metric "Graph file" "$PWD/$GRAPH_FILE"; metric "Size" "$(human_size "$GRAPH_FILE")"; metric "Last updated" "$(date -r "$GRAPH_FILE" '+%Y-%m-%d %H:%M' 2>/dev/null) ($(ago "$age") ago)"

    if have python3; then
        local out k v nodes=0 edges=0 comms=0 iso=0 dang=0 dups=0 kinds=""
        out=$(python3 -c "$PY_GRAPH" "$GRAPH_FILE" 2>/dev/null || true)
        while IFS='=' read -r k v; do
            case "$k" in
                nodes) nodes="$v" ;; edges) edges="$v" ;; communities) comms="$v" ;;
                isolated) iso="$v" ;; dangling) dang="$v" ;; duplicate_ids) dups="$v" ;; kinds) kinds="$v" ;;
            esac
        done <<<"$out"
        metric "Nodes" "$nodes"; metric "Edges" "$edges"; metric "Communities" "$comms"
        metric "Isolated nodes" "$iso"; metric "Dangling edges" "$dang"; metric "Duplicate node ids" "$dups"
        [[ -n "$kinds" ]] && metric "Top node kinds" "$kinds"
        if (( nodes == 0 )); then
            add FAIL "graph content" "0 nodes — graph is empty" "${bk:+restore}" "Rebuild: graphify-setup.sh --rebuild"
        else
            add PASS "graph content" "$nodes nodes, $edges edges, $comms communities"
            (( edges == 0 )) && add WARN "graph edges" "nodes but no edges — extraction likely incomplete" "" "graphify-setup.sh --update"
            local pct=$(( iso * 100 / nodes ))
            if (( pct > 50 )); then add WARN "isolated nodes" "$iso of $nodes ($pct%) have no edges" "" "Often means only partial extraction; run --update"
            else add PASS "isolated nodes" "$iso of $nodes ($pct%)"; fi
            if [[ "$dang" != NA && "$dang" -gt 0 ]]; then add WARN "dangling edges" "$dang edge(s) reference missing nodes" "" "graphify-setup.sh --rebuild"
            else add PASS "dangling edges" "${dang/NA/n/a}"; fi
            (( dups > 0 )) && add WARN "duplicate ids" "$dups duplicate node id(s)" "" "graphify-setup.sh --rebuild"
            (( comms == 0 )) && add WARN "communities" "none detected (clustering missing)" "" "graphify-setup.sh --update"
        fi
    else
        local n; n=$(graph_nodes "$GRAPH_FILE"); metric "Nodes" "$n"
        add PASS "graph content" "$n nodes (python3 missing: detailed metrics skipped)"
    fi

    # staleness: source files newer than the graph
    local newer cnt first
    newer=$(find . \( -name .git -o -name node_modules -o -name "$GRAPHIFY_OUT" -o -name .venv -o -name venv \
            -o -name __pycache__ -o -name dist -o -name build -o -name target -o -name .next \) -prune \
            -o -type f ! -name '.env*' -newer "$GRAPH_FILE" -print 2>/dev/null | head -n 5000 || true)
    cnt=$(grep -c . <<<"$newer" || true)
    if (( cnt > 0 )); then
        first=$(head -n 1 <<<"$newer")
        add WARN "graph freshness" "$cnt file(s) changed since last build (e.g. $first)" "" "graphify-setup.sh --update   (or --update --code-only)"
        metric "Files changed since build" "$cnt"
    else
        add PASS "graph freshness" "no source changes since last build"
        metric "Files changed since build" "0"
    fi

    [[ -f "$GRAPHIFY_OUT/GRAPH_REPORT.md" ]] && add INFO "GRAPH_REPORT.md" "present" || add INFO "GRAPH_REPORT.md" "not generated"
}

check_state() {
    section "Run state (locks, processes, backups)"
    local lock="$GFY_STATE_DIR/lock" pid
    if [[ -d "$lock" ]]; then
        pid=$(cat "$lock/pid" 2>/dev/null || true)
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            add INFO "lock" "held by running pid $pid (a graphify-setup run is active)"
        else
            add FAIL "lock" "stale lock (pid ${pid:-unknown} is dead) — next run would warn/refuse" lock "rm -rf '$lock'"
        fi
    else add PASS "lock" "none"; fi

    if have pgrep; then
        local p cwd found=""
        while IFS= read -r p; do
            [[ -n "$p" && "$p" != "$$" ]] || continue
            cwd=$(readlink "/proc/$p/cwd" 2>/dev/null || true)
            [[ "$cwd" == "$PWD" ]] && found+="$p "
        done < <(pgrep -f 'graphify (watch|extract)' 2>/dev/null || true)
        if [[ -n "$found" ]]; then add INFO "running graphify" "pid(s) $found in this repo"
        else add INFO "running graphify" "no watch/extract process in this repo"; fi
    fi

    local nb newest
    nb=$(ls -1 "$GFY_BACKUP_DIR"/graph-*.json 2>/dev/null | wc -l | tr -d ' ')
    if (( nb > 0 )); then
        newest=$(ls -1t "$GFY_BACKUP_DIR"/graph-*.json | head -n 1)
        if json_valid "$newest"; then add PASS "backups" "$nb stored; newest valid ($(basename "$newest"))"
        else add WARN "backups" "$nb stored; newest is NOT valid JSON ($(basename "$newest"))"; fi
    else
        add INFO "backups" "none yet (created automatically before each build)"
    fi
    add INFO "state dir" "$GFY_STATE_DIR"
}

check_mcp() {
    section "Antigravity / MCP"
    local want="$PWD/$GRAPH_FILE"
    if [[ ! -f "$MCP_CONFIG_FILE" ]]; then
        add WARN "mcp_config.json" "not found: $MCP_CONFIG_FILE" mcp "graphify-setup.sh --mcp   (or run doctor with --fix)"
    elif ! json_valid "$MCP_CONFIG_FILE"; then
        add FAIL "mcp_config.json" "invalid JSON: $MCP_CONFIG_FILE" "" "Fix or remove the file by hand (doctor refuses to overwrite invalid config)"
    elif ! have python3; then
        grep -q '"graphify"' "$MCP_CONFIG_FILE" && add PASS "mcp entry" "graphify entry present" || add WARN "mcp entry" "no graphify entry" "" "graphify-setup.sh --mcp"
    else
        local got cmd gpath
        got=$(python3 -c "$PY_MCP_GET" "$MCP_CONFIG_FILE" 2>/dev/null || true)
        cmd=$(sed -n '1p' <<<"$got"); gpath=$(sed -n '2p' <<<"$got")
        if [[ -z "$cmd" ]]; then
            add WARN "mcp entry" "no 'graphify' server configured" mcp "graphify-setup.sh --mcp   (or run doctor with --fix)"
        else
            add PASS "mcp entry" "graphify server configured"
            if have "$cmd"; then add PASS "mcp command" "'$cmd' found"
            else add FAIL "mcp command" "'$cmd' not found in PATH — Antigravity cannot start the server" "" "Install uv: curl -LsSf https://astral.sh/uv/install.sh | sh"; fi
            if [[ "$gpath" == "$want" ]]; then add PASS "mcp graph path" "points at this repo's graph"
            elif [[ -f "$gpath" ]]; then add INFO "mcp graph path" "points at another repo: $gpath (the MCP config is global; last --mcp wins)"
            else add WARN "mcp graph path" "points at a missing file: $gpath" mcp "graphify-setup.sh --mcp"; fi
        fi
    fi
    if [[ -d .agents ]]; then
        if [[ -L .agent && "$(readlink .agent)" == ".agents" ]]; then add PASS ".agent link" ".agent -> .agents"
        elif [[ -e .agent && ! -L .agent ]]; then add WARN ".agent link" ".agent is a real directory next to .agents" "" "Merge or move .agent by hand, then: ln -s .agents .agent"
        else add WARN ".agent link" "missing or wrong .agent -> .agents compatibility link" agentlink "ln -sfn .agents .agent"; fi
    else
        add INFO ".agents dir" "not present (run 'graphify antigravity install' if you use Antigravity)"
    fi
}

# ---- run-history analysis ---------------------------------------------------
declare -a SIG_ID=(watchdog missing_module extras auth rate_limit incomplete network lock giveup)
declare -a SIG_RE=(
 'watchdog not installed'
 'No module named'
 'package is required|requires the .* package|tree_sitter_sql not installed'
 'PERMISSION_DENIED|UNAUTHENTICATED|API key (not valid|invalid)|HTTP 40[13]'
 '\b429\b|RESOURCE_EXHAUSTED|Too Many Requests|rate.?limit|exceeded.*quota'
 'extraction (was )?incomplete|Refusing to overwrite|dispatched file\(s\) produced no nodes'
 'timed? ?out|Connection (reset|refused|aborted|error)|HTTP 50[234]|Name or service not known|SSLError|Temporary failure'
 'Another graphify run is already active'
 'giving up|Gave up after'
)
declare -a SIG_MEAN=(
 "graphify watch needs 'watchdog', which is missing from graphify's environment"
 "a Python package is missing from graphify's environment"
 "an extras package (gemini/sql) is missing"
 "the Gemini API key was rejected"
 "Gemini rate limit / quota"
 "extraction left files out (incomplete graph)"
 "network / server errors"
 "concurrent run blocked by lock"
 "the script exhausted its retries"
)
declare -a SIG_FIX=(
 "graphify-doctor.sh --fix"
 "graphify-doctor.sh --fix"
 "graphify-doctor.sh --fix"
 "check key: graphify-doctor.sh --online"
 "wait for quota reset or use --code-only"
 "graphify-setup.sh --update (retries only omitted files)"
 "check connectivity / proxy and retry"
 "graphify-doctor.sh --fix (removes stale locks)"
 "see the specific cause above"
)

analyze_logs() {
    section "Run history (graphify-setup logs)"
    RUN_ROWS=(); SIG_ROWS=(); HIST_NOTE=""
    local -a files=(); local f
    while IFS= read -r f; do [[ -n "$f" ]] && files+=("$f"); done \
        < <(ls -1t "$GFY_LOG_DIR"/graphify-setup-*.log 2>/dev/null | head -n "$LOG_COUNT")
    if [[ -n "$EXTRA_LOG" ]]; then
        if [[ -f "$EXTRA_LOG" ]]; then files+=("$EXTRA_LOG"); else add WARN "--log file" "not found: $EXTRA_LOG"; fi
    fi
    if (( ${#files[@]} == 0 )); then add INFO "setup logs" "none in $GFY_LOG_DIR"; return; fi

    local all; all=$(mktmp); cat "${files[@]}" > "$all" 2>/dev/null

    local okc=0 badc=0 name started code args
    for f in "${files[@]}"; do
        name=$(basename "$f")
        started=$(sed -n '1s/^\[\([^]]*\)\].*/\1/p' "$f")
        code=$(grep -E '\] \[INFO\] exit code [0-9]+' "$f" | tail -n 1 | sed -E 's/.*exit code ([0-9]+).*/\1/')
        args=$(sed -n '1s/.*args=//p' "$f")
        [[ -n "$code" ]] || code="?"
        if [[ "$code" == 0 ]]; then okc=$((okc + 1)); elif [[ "$code" != "?" ]]; then badc=$((badc + 1)); fi
        RUN_ROWS+=("${started:-?}|${args:-<none>}|$code|$name")
    done
    add INFO "runs analysed" "${#files[@]} (ok: $okc, failed: $badc)"
    local last="${RUN_ROWS[0]}"
    add INFO "most recent run" "$(cut -d'|' -f1 <<<"$last")  args='$(cut -d'|' -f2 <<<"$last")'  exit=$(cut -d'|' -f3 <<<"$last")"

    local causes
    causes=$(grep -oE 'cause: [a-z_]+' "$all" | sort | uniq -c | sort -rn | awk '{printf "%s×%s  ", $3, $1}')
    [[ -n "$causes" ]] && add INFO "failure causes" "as classified by graphify-setup.sh: $causes"

    local i hits runs_hit
    for ((i = 0; i < ${#SIG_ID[@]}; i++)); do
        hits=$(grep -ciE "${SIG_RE[$i]}" "$all" || true)
        (( hits > 0 )) || continue
        runs_hit=0
        for f in "${files[@]}"; do grep -qiE "${SIG_RE[$i]}" "$f" && runs_hit=$((runs_hit + 1)); done
        SIG_ROWS+=("${SIG_ID[$i]}|$hits|$runs_hit|${SIG_MEAN[$i]}|${SIG_FIX[$i]}")
        add INFO "log: ${SIG_ID[$i]}" "$hits hit(s) in $runs_hit run(s) — ${SIG_MEAN[$i]}"
    done
    if grep -q 'watchdog not installed' "$all" && grep -q 'cause: unknown' "$all"; then
        HIST_NOTE="The watchdog failure was classified as 'unknown' by graphify-setup.sh, so it retried instead of stopping with a clear message. The --fix patch teaches the script to treat it as a missing dependency."
        add INFO "classifier gap" "$HIST_NOTE"
    fi
}

smoke_test() {
    (( SMOKE )) || return 0
    section "Smoke test: graphify watch"
    if [[ -z "$GFY_BIN" ]]; then add INFO "watch smoke test" "skipped (graphify missing)"; return; fi
    if ! have timeout; then add INFO "watch smoke test" "skipped (no 'timeout' command)"; return; fi
    local d out rc=0
    d=$(mktemp -d "${TMPDIR:-/tmp}/graphify-doctor-smoke.XXXXXX"); TMP_DIRS+=("$d")
    out=$(mktmp)
    ( cd "$d" && timeout -k 2 6 graphify watch "$d" >"$out" 2>&1 ) || rc=$?
    if (( rc == 124 || rc == 137 )); then
        add PASS "watch smoke test" "watcher started and kept running for 6s"
    elif grep -qiE 'not installed|No module named' "$out"; then
        add FAIL "watch smoke test" "$(grep -iE 'not installed|No module named' "$out" | head -n 1)" install "$(fix_hint_watchdog)"
    elif (( rc == 0 )); then
        add WARN "watch smoke test" "watcher exited immediately (exit 0): $(head -n 1 "$out")"
    else
        add FAIL "watch smoke test" "exit $rc: $(head -n 1 "$out")"
    fi
}

run_all_checks() {
    R_S=(); R_C=(); R_N=(); R_D=(); R_F=(); R_H=(); M_K=(); M_V=()
    check_system
    check_install
    check_deps
    check_path
    check_setup_script
    check_api_key
    check_graph
    check_state
    check_mcp
    analyze_logs
    smoke_test
}

# ============================================================================
# FIXES
# ============================================================================
flog() { FIX_LOG+=("$1|$2"); printf '  %s%s%s %s\n' "$( [[ $1 == OK ]] && echo "$GREEN" || { [[ $1 == SKIP ]] && echo "$YELLOW" || echo "$RED"; } )" "$1" "$NC" "$2"; }

run_indented() { "$@" 2>&1 | sed 's/^/      /'; return "${PIPESTATUS[0]}"; }

fix_install() {
    note "Installing/repairing graphify with watchdog + extras..."
    local method="$GFY_METHOD" s installed="" py="${GFY_PY:-python3}" venv_flag="--user"
    if [[ -z "$GFY_BIN" ]]; then
        if have uv; then method=uv; elif have pipx; then method=pipx; else method=pip; fi
    fi
    # fall back if the preferred tool vanished
    case "$method" in
        uv)   have uv   || { have pipx && method=pipx || method=pip; } ;;
        pipx) have pipx || { have uv && method=uv || method=pip; } ;;
    esac
    if [[ "$method" == pip ]] && ! "$py" -m pip --version >/dev/null 2>&1; then
        flog FAIL "no installer available (need uv, pipx or pip). Install uv: curl -LsSf https://astral.sh/uv/install.sh | sh"
        return 1
    fi

    case "$method" in
        uv)
            for s in "${GFY_PKG_SPECS[@]}"; do
                note "uv tool install \"$s\" --with watchdog --force"
                if run_indented uv tool install "$s" --with watchdog --force; then installed="$s"; break; fi
            done
            if [[ -z "$installed" && -n "$GFY_BIN" ]]; then
                note "Falling back to: uv pip install --python $py watchdog (not persistent across reinstalls)"
                run_indented uv pip install --python "$py" watchdog && installed="watchdog-only"
            fi ;;
        pipx)
            for s in "${GFY_PKG_SPECS[@]}"; do
                note "pipx install \"$s\" --force"
                if run_indented pipx install "$s" --force; then installed="$s"; break; fi
            done
            if [[ -n "$installed" ]]; then
                note "pipx inject --force graphifyy watchdog"
                run_indented pipx inject --force graphifyy watchdog || { flog FAIL "pipx inject watchdog failed"; return 1; }
            fi ;;
        pip)
            "$py" -c 'import sys;sys.exit(0 if sys.prefix != sys.base_prefix else 1)' 2>/dev/null && venv_flag=""
            for s in "${GFY_PKG_SPECS[@]}"; do
                note "$py -m pip install ${venv_flag:+$venv_flag }\"$s\" watchdog"
                # shellcheck disable=SC2086
                if run_indented "$py" -m pip install $venv_flag "$s" watchdog; then installed="$s"; break; fi
            done
            [[ -n "$installed" ]] || note "If pip reported 'externally-managed-environment', install uv or pipx instead." ;;
    esac
    hash -r 2>/dev/null || true
    if [[ -z "$installed" ]]; then flog FAIL "could not install graphify/watchdog via $method"; return 1; fi
    flog OK "installed via $method (spec: $installed) with watchdog"
    # Re-discover so later fixes/checks see the fresh environment
    GFY_BIN=$(command -v graphify 2>/dev/null || true)
    [[ -n "$GFY_BIN" ]] && find_graphify_python
    return 0
}

fix_lock() {
    rm -rf -- "$GFY_STATE_DIR/lock" && flog OK "removed stale lock $GFY_STATE_DIR/lock" || flog FAIL "could not remove stale lock"
}

fix_env() {
    local f
    for f in .env "$HOME/.env"; do
        [[ -f "$f" ]] || continue
        local mode; mode=$(file_mode "$f")
        if [[ -n "$mode" && "$mode" =~ [0-7][0-7][0-7]$ ]] && (( (8#${mode: -3}) & 8#077 )); then
            chmod 600 "$f" && flog OK "chmod 600 $f (was $mode)"
        fi
    done
    if [[ -f .env ]] && in_git && ! git ls-files --error-unmatch .env >/dev/null 2>&1 && ! git check-ignore -q .env 2>/dev/null; then
        local top; top=$(git rev-parse --show-toplevel 2>/dev/null)
        if [[ "$top" == "$PWD" ]]; then
            { [[ -s .gitignore && -n "$(tail -c1 .gitignore)" ]] && printf '\n'; printf '.env\n'; } >> .gitignore
            flog OK "added .env to .gitignore"
        else
            flog SKIP ".env not ignored but repo root differs ($top): add it to that .gitignore"
        fi
    fi
}

fix_restore() {
    local bk; bk=$(latest_valid_backup || true)
    if [[ -z "$bk" ]]; then flog SKIP "no valid backup to restore"; return 1; fi
    if [[ -d "$GFY_STATE_DIR/lock" ]] && kill -0 "$(cat "$GFY_STATE_DIR/lock/pid" 2>/dev/null)" 2>/dev/null; then
        flog SKIP "a graphify run is active; not touching graph.json"; return 1
    fi
    mkdir -p "$GRAPHIFY_OUT"
    if [[ -f "$GRAPH_FILE" ]]; then
        cp -p "$GRAPH_FILE" "$GFY_BACKUP_DIR/corrupt-graph-$(date +%Y%m%d-%H%M%S).json" 2>/dev/null || true
    fi
    cp -p "$bk" "$GRAPH_FILE" && flog OK "restored graph.json from $(basename "$bk") ($(graph_nodes "$GRAPH_FILE") nodes); bad copy kept in backups/" \
        || flog FAIL "restore failed"
}

fix_agentlink() {
    if [[ -e .agent && ! -L .agent ]]; then flog SKIP ".agent is a real directory; not replacing"; return 1; fi
    ln -sfn .agents .agent && flog OK "linked .agent -> .agents" || flog FAIL "could not create .agent link"
}

fix_mcp() {
    have python3 || { flog FAIL "python3 required to merge MCP config safely"; return 1; }
    local dir tmp; dir=$(dirname "$MCP_CONFIG_FILE")
    mkdir -p "$dir"
    if [[ -f "$MCP_CONFIG_FILE" ]]; then
        json_valid "$MCP_CONFIG_FILE" || { flog FAIL "$MCP_CONFIG_FILE is invalid JSON; refusing to overwrite"; return 1; }
        local bak="$MCP_CONFIG_FILE.bak.$(date +%Y%m%d-%H%M%S)"
        cp -p "$MCP_CONFIG_FILE" "$bak" && note "Backed up MCP config -> $bak"
    fi
    tmp=$(mktmp)
    python3 -c "$PY_MCP" "$MCP_CONFIG_FILE" "$PWD/$GRAPH_FILE" > "$tmp" 2>/dev/null || { flog FAIL "MCP merge failed"; return 1; }
    json_valid "$tmp" || { flog FAIL "generated MCP config invalid; original untouched"; return 1; }
    cat "$tmp" > "$MCP_CONFIG_FILE" && flog OK "MCP server 'graphify' -> $PWD/$GRAPH_FILE"
}

fix_path() {
    local bindir rc line marker="# added by graphify-doctor"
    bindir=$(dirname "${GFY_BIN:-$HOME/.local/bin/graphify}")
    case "$(basename "${SHELL:-bash}")" in
        zsh) rc="$HOME/.zshrc" ;; bash) rc="$HOME/.bashrc" ;; *) rc="$HOME/.profile" ;;
    esac
    line="export PATH=\"$bindir:\$PATH\""
    if grep -qF "$marker" "$rc" 2>/dev/null; then flog SKIP "$rc already has a graphify-doctor PATH entry (restart your shell)"; return 0; fi
    if (( ! ASSUME_YES )); then
        if [[ -t 0 ]]; then
            local r; read -r -p "  Append '$line' to $rc? [y/N] " r || r=n
            [[ "$r" =~ ^[Yy] ]] || { flog SKIP "PATH not modified (run: $line)"; return 0; }
        else
            flog SKIP "PATH not modified (non-interactive; use -y or run: $line)"; return 0
        fi
    fi
    { printf '\n%s\n%s\n' "$marker" "$line"; } >> "$rc" && flog OK "appended PATH entry to $rc (restart your shell or: source $rc)"
}

fix_setup() {
    local s="$SETUP_SCRIPT"
    [[ -f "$s" ]] || { flog SKIP "setup script not found"; return 1; }
    [[ -x "$s" ]] || { chmod +x "$s" && flog OK "chmod +x $s"; }
    if grep -q $'\r' "$s" 2>/dev/null; then
        cp -p "$s" "$s.bak.$(date +%Y%m%d-%H%M%S)"
        sed -i 's/\r$//' "$s" 2>/dev/null || sed -i '' 's/\r$//' "$s"
        flog OK "converted CRLF -> LF in $s"
    fi
    (( NO_PATCH )) && { flog SKIP "patching disabled (--no-patch)"; return 0; }
    have python3 || { flog SKIP "python3 required to patch $s"; return 1; }

    local tmp out pid state desc n=0
    tmp=$(mktmp)
    out=$(python3 -c "$PY_PATCH" "$s" apply "$tmp" 2>/dev/null || true)
    while IFS=$'\t' read -r pid state desc; do
        [[ "$state" == patched ]] && n=$((n + 1))
    done <<<"$out"
    if (( n == 0 )); then flog SKIP "no patches applicable to $s"; return 0; fi
    if ! bash -n "$tmp" 2>/dev/null; then flog FAIL "patched script failed 'bash -n'; $s left untouched"; return 1; fi
    local bak="$s.bak.$(date +%Y%m%d-%H%M%S)"
    cp -p "$s" "$bak" && cat "$tmp" > "$s" || { flog FAIL "could not write $s"; return 1; }
    flog OK "patched $s ($n change(s)); backup: $bak"
    while IFS=$'\t' read -r pid state desc; do
        [[ "$state" == patched ]] && printf '      - %s\n' "$desc"
    done <<<"$out"
}

apply_fixes() {
    FIX_LOG=()
    local -a wanted=(); local id i
    for id in install lock env restore agentlink mcp path setup; do
        for ((i = 0; i < ${#R_F[@]}; i++)); do
            if [[ "${R_F[$i]}" == "$id" && "${R_S[$i]}" != PASS ]]; then wanted+=("$id"); break; fi
        done
    done
    printf '\n%sApplying fixes%s\n' "$BOLD" "$NC"
    if (( ${#wanted[@]} == 0 )); then flog SKIP "nothing the doctor can fix automatically"; return; fi
    for id in "${wanted[@]}"; do
        case "$id" in
            install)   fix_install ;;
            lock)      fix_lock ;;
            env)       fix_env ;;
            restore)   fix_restore ;;
            agentlink) fix_agentlink ;;
            mcp)       fix_mcp ;;
            path)      fix_path ;;
            setup)     fix_setup ;;
        esac
    done
}

# ============================================================================
# REPORTING
# ============================================================================
cell() { local v="${1//$'\n'/ }"; v="${v//|/\\|}"; printf '%s' "$v"; }

verdict() {
    local f w; f=$(count_status FAIL); w=$(count_status WARN)
    if (( f > 0 )); then echo "UNHEALTHY"; elif (( w > 0 )); then echo "DEGRADED"; else echo "HEALTHY"; fi
}

print_summary() {
    local p w f v col
    p=$(count_status PASS); w=$(count_status WARN); f=$(count_status FAIL); v=$(verdict)
    case "$v" in HEALTHY) col="$GREEN" ;; DEGRADED) col="$YELLOW" ;; *) col="$RED" ;; esac
    printf '\n%s━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━%s\n' "$CYAN" "$NC"
    printf '%sGraphify health: %s%s%s   %s✔ %s%s  %s▲ %s%s  %s✘ %s%s\n' "$BOLD" "$col" "$v" "$NC" "$GREEN" "$p" "$NC" "$YELLOW" "$w" "$NC" "$RED" "$f" "$NC"
    printf '%s━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━%s\n' "$CYAN" "$NC"

    local i shown=0 fixable=0
    for ((i = 0; i < ${#R_S[@]}; i++)); do
        [[ "${R_S[$i]}" == FAIL || "${R_S[$i]}" == WARN ]] || continue
        (( shown == 0 )) && printf '%sNeeds attention:%s\n' "$BOLD" "$NC"
        shown=$((shown + 1))
        printf '  %s %s — %s\n' "$([[ ${R_S[$i]} == FAIL ]] && echo "${RED}✘${NC}" || echo "${YELLOW}▲${NC}")" "${R_N[$i]}" "${R_D[$i]}"
        [[ -n "${R_H[$i]}" ]] && printf '      %s→ %s%s\n' "$DIM" "${R_H[$i]}" "$NC"
        [[ -n "${R_F[$i]}" ]] && fixable=$((fixable + 1))
    done
    if (( DO_FIX == 0 && fixable > 0 )); then
        printf '\n%s%d issue(s) can be repaired automatically:%s  %s --fix\n' "$BOLD" "$fixable" "$NC" "$SELF"
    fi
}

write_report() {
    local out="$1" i ts v
    ts=$(date '+%Y-%m-%d %H:%M:%S %Z'); v=$(verdict)
    {
        printf '# Graphify Health Report\n\n'
        printf '| | |\n|---|---|\n'
        printf '| **Verdict** | **%s** |\n' "$v"
        printf '| Repo | `%s` |\n' "$PWD"
        printf '| Generated | %s |\n' "$ts"
        printf '| Host | %s |\n' "$(cell "$(uname -srm)")"
        printf '| graphify | %s (%s, `%s`) |\n' "${GFY_VER:-$([[ -n "$GFY_BIN" ]] && echo "version unknown" || echo "NOT INSTALLED")}" "${GFY_METHOD:-n/a}" "${GFY_BIN:-n/a}"
        printf '| Backend | %s |\n' "$BACKEND"
        printf '| Doctor | v%s%s |\n\n' "$DOCTOR_VERSION" "$( (( DO_FIX )) && echo ' (ran with --fix)')"
        printf '**Totals:** %s passed, %s warnings, %s failures\n\n' "$(count_status PASS)" "$(count_status WARN)" "$(count_status FAIL)"

        if (( ${#B_S[@]} > 0 )); then
            local bf=0 bw=0
            for ((i = 0; i < ${#B_S[@]}; i++)); do
                [[ "${B_S[$i]}" == FAIL ]] && bf=$((bf + 1)); [[ "${B_S[$i]}" == WARN ]] && bw=$((bw + 1))
            done
            printf '**Before fixes:** %s failures, %s warnings → **After:** %s failures, %s warnings\n\n' "$bf" "$bw" "$(count_status FAIL)" "$(count_status WARN)"
        fi

        if (( ${#FIX_LOG[@]} > 0 )); then
            printf '## Fixes applied\n\n'
            local row
            for row in "${FIX_LOG[@]}"; do printf -- '- **%s** — %s\n' "${row%%|*}" "${row#*|}"; done
            printf '\n'
        fi

        local any=0
        for ((i = 0; i < ${#R_S[@]}; i++)); do
            [[ "${R_S[$i]}" == FAIL || "${R_S[$i]}" == WARN ]] || continue
            (( any == 0 )) && printf '## Open issues\n\n| Status | Check | Problem | How to fix |\n|---|---|---|---|\n'
            any=1
            printf '| %s | %s | %s | %s |\n' "${R_S[$i]}" "$(cell "${R_N[$i]}")" "$(cell "${R_D[$i]}")" \
                "$(cell "${R_H[$i]:-${R_F[$i]:+run \`graphify-doctor.sh --fix\`}}")"
        done
        (( any )) && printf '\n'
        (( any == 0 )) && printf '## Open issues\n\nNone. 🎉\n\n'

        printf '## All checks\n'
        local cur=""
        for ((i = 0; i < ${#R_S[@]}; i++)); do
            if [[ "${R_C[$i]}" != "$cur" ]]; then
                cur="${R_C[$i]}"; printf '\n### %s\n\n| Status | Check | Detail |\n|---|---|---|\n' "$cur"
            fi
            printf '| %s | %s | %s |\n' "${R_S[$i]}" "$(cell "${R_N[$i]}")" "$(cell "${R_D[$i]}")"
        done

        if (( ${#M_K[@]} > 0 )); then
            printf '\n## Graph metrics\n\n| Metric | Value |\n|---|---|\n'
            for ((i = 0; i < ${#M_K[@]}; i++)); do printf '| %s | %s |\n' "${M_K[$i]}" "$(cell "${M_V[$i]}")"; done
        fi

        if (( ${#RUN_ROWS[@]} > 0 )); then
            printf '\n## Recent runs\n\n| Started | Args | Exit | Log |\n|---|---|---|---|\n'
            local r a b c d
            for r in "${RUN_ROWS[@]}"; do IFS='|' read -r a b c d <<<"$r"; printf '| %s | `%s` | %s | %s |\n' "$a" "$(cell "$b")" "$c" "$d"; done
        fi
        if (( ${#SIG_ROWS[@]} > 0 )); then
            printf '\n## Error signatures seen in logs\n\n| Signature | Hits | Runs | Meaning | Remedy |\n|---|---|---|---|---|\n'
            local r a b c d e
            for r in "${SIG_ROWS[@]}"; do IFS='|' read -r a b c d e <<<"$r"; printf '| %s | %s | %s | %s | %s |\n' "$a" "$b" "$c" "$(cell "$d")" "$(cell "$e")"; done
            [[ -n "$HIST_NOTE" ]] && printf '\n> %s\n' "$HIST_NOTE"
        fi

        printf '\n## Next steps\n\n'
        if [[ "$v" == HEALTHY ]]; then
            printf -- '- Everything checks out. Resume with `graphify-setup.sh --watch` or `--update`.\n'
        else
            (( DO_FIX == 0 )) && printf -- '- Run `graphify-doctor.sh --fix` to repair the automatically fixable items above.\n'
            printf -- '- Handle any items in *Open issues* that need a manual step.\n'
            printf -- '- Then re-run `graphify-doctor.sh` to confirm, and `graphify-setup.sh --watch` / `--update`.\n'
        fi
        printf '\n---\n_Generated by graphify-doctor.sh v%s_\n' "$DOCTOR_VERSION"
    } > "$out"
}

# ============================================================================
# CLI
# ============================================================================
usage() { awk 'NR > 2 && /^#/ { sub(/^# ?/, ""); print; next } NR > 2 { exit }' "$SELF"; }

main() {
    local target_dir=""
    while (( $# )); do
        case "$1" in
            -h|--help) usage; exit 0 ;;
            --version) echo "graphify-doctor $DOCTOR_VERSION"; exit 0 ;;
            -C|--dir)  shift; [[ -n "${1:-}" ]] || die $EX_USAGE "--dir needs a directory"; target_dir="$1" ;;
            --fix) DO_FIX=1 ;;
            -y|--yes) ASSUME_YES=1 ;;
            --no-patch) NO_PATCH=1 ;;
            --online) ONLINE=1 ;;
            --smoke) SMOKE=1 ;;
            --setup)   shift; [[ -n "${1:-}" ]] || die $EX_USAGE "--setup needs a path"; SETUP_SCRIPT="$1" ;;
            --log)     shift; [[ -n "${1:-}" ]] || die $EX_USAGE "--log needs a file"; EXTRA_LOG="$1" ;;
            --logs)    shift; [[ "${1:-}" =~ ^[0-9]+$ ]] || die $EX_USAGE "--logs needs a number"; LOG_COUNT="$1" ;;
            --backend) shift; [[ -n "${1:-}" ]] || die $EX_USAGE "--backend needs a value"; BACKEND="$1" ;;
            --report)  shift; [[ -n "${1:-}" ]] || die $EX_USAGE "--report needs a path"; REPORT_FILE="$1" ;;
            --no-report) NO_REPORT=1 ;;
            --print-report) PRINT_REPORT=1 ;;
            *) printf 'Unknown option: %s\n\n' "$1" >&2; usage >&2; exit $EX_USAGE ;;
        esac
        shift
    done

    # resolve user-supplied paths before we cd
    [[ -n "$SETUP_SCRIPT" ]] && SETUP_SCRIPT="$(cd "$(dirname "$SETUP_SCRIPT")" 2>/dev/null && pwd)/$(basename "$SETUP_SCRIPT")"
    [[ -n "$EXTRA_LOG" && -f "$EXTRA_LOG" ]] && EXTRA_LOG="$(cd "$(dirname "$EXTRA_LOG")" && pwd)/$(basename "$EXTRA_LOG")"
    [[ -n "$REPORT_FILE" ]] && REPORT_FILE="$(cd "$(dirname "$REPORT_FILE")" 2>/dev/null && pwd)/$(basename "$REPORT_FILE")"

    if [[ -n "$target_dir" ]]; then
        [[ -d "$target_dir" ]] || die $EX_USAGE "Not a directory: $target_dir"
        cd "$target_dir" || die $EX_USAGE "Cannot enter $target_dir"
    fi

    if [[ -z "$SETUP_SCRIPT" ]]; then
        if   [[ -f "$SELF_DIR/graphify-setup.sh" ]]; then SETUP_SCRIPT="$SELF_DIR/graphify-setup.sh"
        elif have graphify-setup.sh;                  then SETUP_SCRIPT="$(command -v graphify-setup.sh)"
        elif [[ -f "$PWD/graphify-setup.sh" ]];       then SETUP_SCRIPT="$PWD/graphify-setup.sh"; fi
    fi

    # state dir keyed exactly like graphify-setup.sh so logs/backups line up
    local key
    key="$(basename "$PWD")-$(printf '%s' "$PWD" | cksum | cut -d' ' -f1)"
    GFY_STATE_DIR="${GFY_STATE_DIR_OVERRIDE:-${XDG_STATE_HOME:-$HOME/.local/state}/graphify/$key}"
    GFY_LOG_DIR="$GFY_STATE_DIR/logs"; GFY_BACKUP_DIR="$GFY_STATE_DIR/backups"; REPORT_DIR="$GFY_STATE_DIR/reports"

    printf '%s%sGraphify Doctor v%s%s  —  %s\n' "$BOLD" "$BLUE" "$DOCTOR_VERSION" "$NC" "$PWD"
    (( DO_FIX )) && printf '%sMode: diagnose + repair (--fix)%s\n' "$DIM" "$NC" || printf '%sMode: read-only diagnosis (add --fix to repair)%s\n' "$DIM" "$NC"

    run_all_checks

    if (( DO_FIX )); then
        # snapshot "before"
        B_S=("${R_S[@]}"); B_C=("${R_C[@]}"); B_N=("${R_N[@]}"); B_D=("${R_D[@]}"); B_F=("${R_F[@]}"); B_H=("${R_H[@]}")
        apply_fixes
        if (( ${#FIX_LOG[@]} > 0 )); then
            printf '\n%sRe-checking after fixes...%s\n' "$DIM" "$NC"
            QUIET=1; run_all_checks; QUIET=0
        fi
    fi

    print_summary

    if (( ! NO_REPORT )); then
        local rf="$REPORT_FILE"
        if [[ -z "$rf" ]]; then
            mkdir -p "$REPORT_DIR" 2>/dev/null && rf="$REPORT_DIR/doctor-$(date +%Y%m%d-%H%M%S).md"
        fi
        if [[ -n "$rf" ]] && write_report "$rf" 2>/dev/null; then
            [[ -z "$REPORT_FILE" ]] && ln -sfn "$(basename "$rf")" "$REPORT_DIR/doctor-latest.md" 2>/dev/null
            printf '\n%sReport:%s %s\n' "$BOLD" "$NC" "$rf"
            (( PRINT_REPORT )) && { printf '\n'; cat "$rf"; }
        else
            printf '\n%s[WARN]%s could not write report file\n' "$YELLOW" "$NC" >&2
        fi
    fi

    local f w; f=$(count_status FAIL); w=$(count_status WARN)
    if (( f > 0 )); then exit $EX_FAIL; elif (( w > 0 )); then exit $EX_WARN; fi
    exit $EX_OK
}

main "$@"
