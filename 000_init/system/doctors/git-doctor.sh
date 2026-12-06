#!/usr/bin/env bash
# ==============================================================================
# Script Name: git-doctor.sh
# Path:        scripts/lib/git/git-doctor.sh
# Description: Self-analyzing, interactive Git diagnostic & repair utility.
#              Detects common issues with pushing, merging, conflicts, remotes,
#              branch divergence, and GitHub PR workflows (e.g., origin/HEAD
#              missing, auto-merge disabled, merge conflicts, detached HEAD,
#              lock files). Explains each problem using the structured format:
#                - Issue
#                - Suggestion
#                - Preferred
#                - Caution
#              and offers interactive fixes, diff inspection, and branch comparison.
#
# Usage:
#   Direct execution:
#     ./scripts/lib/git/git-doctor.sh [options]
#   Or sourced as a library:
#     source scripts/lib/git/git-doctor.sh
#     git_doctor_run
# ==============================================================================

# Ensure safe execution without breaking parent shell when sourced
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    set -uo pipefail
fi

# ------------------------------------------------------------------------------
# Color & Formatting Definitions
# ------------------------------------------------------------------------------
if [[ -t 1 ]]; then
    GD_RED='\033[0;31m'
    GD_GREEN='\033[0;32m'
    GD_YELLOW='\033[1;33m'
    GD_BLUE='\033[0;34m'
    GD_MAGENTA='\033[0;35m'
    GD_CYAN='\033[0;36m'
    GD_BOLD='\033[1m'
    GD_DIM='\033[2m'
    GD_RESET='\033[0m'
else
    GD_RED=''
    GD_GREEN=''
    GD_YELLOW=''
    GD_BLUE=''
    GD_MAGENTA=''
    GD_CYAN=''
    GD_BOLD=''
    GD_DIM=''
    GD_RESET=''
fi

# Global state counters
GD_ISSUES_FOUND=0
GD_ISSUES_FIXED=0
GD_AUTO_MODE=false

# ------------------------------------------------------------------------------
# UI & Output Helpers
# ------------------------------------------------------------------------------
git_doctor_banner() {
    echo -e "${GD_CYAN}${GD_BOLD}"
    echo "=============================================================================="
    echo "  🩺 GIT DOCTOR - Interactive Git Diagnostic, Diff & Recovery Assistant"
    echo "=============================================================================="
    echo -e "${GD_RESET}"
}

git_doctor_section() {
    echo -e "\n${GD_BLUE}${GD_BOLD}▶ $1${GD_RESET}"
    echo -e "${GD_DIM}------------------------------------------------------------------------------${GD_RESET}"
}

git_doctor_info() {
    echo -e "${GD_CYAN}[INFO]${GD_RESET} $*"
}

git_doctor_success() {
    echo -e "${GD_GREEN}[OK]${GD_RESET}   $*"
}

git_doctor_warn() {
    echo -e "${GD_YELLOW}[WARN]${GD_RESET} $*"
}

git_doctor_error() {
    echo -e "${GD_RED}[ERR]${GD_RESET}  $*"
}

# Structured Issue Report matching requested specification:
#   Issue:
#   Suggestion:
#   Preferred:
#   Caution:
git_doctor_report_issue() {
    local title="$1"
    local issue_desc="$2"
    local suggestion_desc="$3"
    local preferred_desc="$4"
    local caution_desc="$5"

    ((GD_ISSUES_FOUND++)) || true

    echo ""
    echo -e "${GD_RED}${GD_BOLD}⚠ DETECTED PROBLEM #${GD_ISSUES_FOUND}: ${title}${GD_RESET}"
    echo -e "${GD_DIM}==============================================================================${GD_RESET}"
    echo -e "${GD_BOLD}${GD_RED}Issue:${GD_RESET}      ${issue_desc}"
    echo -e "${GD_BOLD}${GD_CYAN}Suggestion:${GD_RESET} ${suggestion_desc}"
    echo -e "${GD_BOLD}${GD_GREEN}Preferred:${GD_RESET}  ${preferred_desc}"
    echo -e "${GD_BOLD}${GD_YELLOW}Caution:${GD_RESET}    ${caution_desc}"
    echo -e "${GD_DIM}==============================================================================${GD_RESET}"
}

git_doctor_confirm() {
    local prompt="${1:-Apply preferred fix now?}"
    if [[ "${GD_AUTO_MODE}" == "true" ]]; then
        echo -e "${GD_CYAN}${prompt} [y/N]: y (auto-mode)${GD_RESET}"
        return 0
    fi
    local ans
    read -r -p "$(echo -e "${GD_BOLD}${prompt} [y/N]: ${GD_RESET}")" ans
    case "${ans}" in
        [yY]|[yY][eE][sS]) return 0 ;;
        *) return 1 ;;
    esac
}

git_doctor_choose() {
    local prompt="$1"
    shift
    local options=("$@")
    echo -e "\n${GD_BOLD}${prompt}${GD_RESET}"
    local i=1
    for opt in "${options[@]}"; do
        echo -e "  ${GD_CYAN}${i})${GD_RESET} ${opt}"
        ((i++))
    done
    local choice
    while true; do
        read -r -p "$(echo -e "${GD_BOLD}Select an option [1-${#options[@]}]: ${GD_RESET}")" choice
        if [[ "${choice}" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= ${#options[@]} )); then
            return $((choice - 1))
        fi
        echo -e "${GD_YELLOW}Invalid selection. Please enter a number between 1 and ${#options[@]}.${GD_RESET}"
    done
}

# ------------------------------------------------------------------------------
# Helper: Detect Default Base Branch Safely
# ------------------------------------------------------------------------------
git_doctor_detect_base_branch() {
    local remote="${1:-origin}"
    local base=""

    # 1. Try symbolic-ref on remote HEAD
    base="$(git symbolic-ref --quiet --short "refs/remotes/${remote}/HEAD" 2>/dev/null | sed "s|^${remote}/||" || true)"
    if [[ -n "${base}" ]]; then
        echo "${base}"
        return 0
    fi

    # 2. Try querying GitHub CLI if available
    if command -v gh >/dev/null 2>&1; then
        base="$(gh repo view --json defaultBranchRef --jq '.defaultBranchRef.name' 2>/dev/null || true)"
        if [[ -n "${base}" && "${base}" != "null" ]]; then
            echo "${base}"
            return 0
        fi
    fi

    # 3. Try common default branch names in remote refs
    local candidate
    for candidate in main master develop trunk; do
        if git show-ref --verify --quiet "refs/remotes/${remote}/${candidate}" 2>/dev/null || \
           git show-ref --verify --quiet "refs/heads/${candidate}" 2>/dev/null; then
            echo "${candidate}"
            return 0
        fi
    done

    return 1
}

# ------------------------------------------------------------------------------
# Check 1: Inside a Valid Git Repository & Stale Lock Files
# ------------------------------------------------------------------------------
git_doctor_check_repo_and_locks() {
    git_doctor_section "1. Repository Integrity & Lock Check"

    if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        git_doctor_report_issue \
            "Not a Git Repository" \
            "The current directory ($(pwd)) is not inside a valid Git working tree." \
            "1) Navigate (cd) to your project root directory, or 2) Initialize a new repository with 'git init'." \
            "Change directory to the existing repository root before running git operations." \
            "Running 'git init' in the wrong folder creates an empty nested repository instead of fixing your project."
        return 1
    fi

    local git_dir
    git_dir="$(git rev-parse --git-dir 2>/dev/null)"
    git_doctor_success "Git repository detected (${git_dir})."

    # Check for stale .git/index.lock or other lock files
    if [[ -f "${git_dir}/index.lock" ]]; then
        git_doctor_report_issue \
            "Stale Git Lock File (${git_dir}/index.lock)" \
            "A '${git_dir}/index.lock' file exists. Another git process may have crashed or is currently running, blocking all new commits, merges, or checkouts." \
            "1) Verify no other git process is active ('ps aux | grep git') and remove '${git_dir}/index.lock'. 2) Wait if an IDE or background fetch is still running." \
            "Check for active git processes and safely delete '${git_dir}/index.lock'." \
            "Deleting index.lock while another git process is actively writing to the index can corrupt the staging area."

        if git_doctor_confirm "Remove stale '${git_dir}/index.lock' now?"; then
            rm -f "${git_dir}/index.lock" && {
                git_doctor_success "Removed ${git_dir}/index.lock."
                ((GD_ISSUES_FIXED++)) || true
            }
        fi
    else
        git_doctor_success "No stale lock files found."
    fi
    return 0
}

# ------------------------------------------------------------------------------
# Check 2: Remote 'origin' & refs/remotes/origin/HEAD Symbolic Ref
# ------------------------------------------------------------------------------
git_doctor_check_remote_head() {
    git_doctor_section "2. Remote Configuration & Default Base Branch (origin/HEAD)"

    if ! git remote get-url origin >/dev/null 2>&1; then
        git_doctor_report_issue \
            "Missing 'origin' Remote" \
            "No remote named 'origin' is configured for this repository. Push, pull, and PR scripts cannot communicate with a remote server." \
            "1) Add a remote using 'git remote add origin <url>'. 2) Check existing remotes with 'git remote -v'." \
            "Configure 'origin' pointing to your primary remote repository URL." \
            "Pushing to the wrong remote URL may expose code to an unintended repository."

        if git_doctor_confirm "Would you like to configure the 'origin' remote URL now?"; then
            local remote_url
            read -r -p "Enter remote origin URL: " remote_url
            if [[ -n "${remote_url}" ]]; then
                git remote add origin "${remote_url}" && {
                    git_doctor_success "Added remote 'origin' -> ${remote_url}"
                    ((GD_ISSUES_FIXED++)) || true
                }
            fi
        fi
        return 0
    fi

    local origin_url
    origin_url="$(git remote get-url origin 2>/dev/null)"
    git_doctor_success "Remote 'origin' configured: ${origin_url}"

    # Check refs/remotes/origin/HEAD symbolic ref
    # Matches exact error: "fatal: ref refs/remotes/origin/HEAD is not a symbolic ref"
    if ! git symbolic-ref -q refs/remotes/origin/HEAD >/dev/null 2>&1; then
        local guessed_base
        guessed_base="$(git_doctor_detect_base_branch origin || echo "main")"

        git_doctor_report_issue \
            "Missing Remote Default Branch Reference (refs/remotes/origin/HEAD is not a symbolic ref)" \
            "Git does not have 'refs/remotes/origin/HEAD' set locally (error: 'fatal: ref refs/remotes/origin/HEAD is not a symbolic ref'). Because of this, automation scripts fail to detect the base branch ('Base branch detected: <empty>')." \
            "1) Run 'git remote set-head origin --auto' to query the remote server for its default branch. 2) Manually set it locally via 'git remote set-head origin ${guessed_base}'." \
            "Run 'git remote set-head origin --auto' (with fallback to 'git remote set-head origin ${guessed_base}') so Git and PR scripts always know the default base branch." \
            "'git remote set-head origin --auto' requires network access to the remote. Setting the wrong branch manually could cause scripts to target the wrong base branch for diffs or PRs."

        git_doctor_choose "How would you like to fix refs/remotes/origin/HEAD?" \
            "[Preferred] Auto-detect from remote ('git remote set-head origin --auto', fallback to '${guessed_base}')" \
            "Set manually to '${guessed_base}' ('git remote set-head origin ${guessed_base}')" \
            "Specify a custom default branch name" \
            "Skip for now"
        local choice=$?

        case ${choice} in
            0)
                git_doctor_info "Running: git remote set-head origin --auto ..."
                if git remote set-head origin --auto 2>/dev/null; then
                    local resolved
                    resolved="$(git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null)"
                    git_doctor_success "Successfully set origin/HEAD -> ${resolved}"
                    ((GD_ISSUES_FIXED++)) || true
                else
                    git_doctor_warn "Network auto-detection failed or offline. Falling back to 'git remote set-head origin ${guessed_base}'..."
                    if git remote set-head origin "${guessed_base}" 2>/dev/null; then
                        git_doctor_success "Successfully set origin/HEAD -> origin/${guessed_base}"
                        ((GD_ISSUES_FIXED++)) || true
                    else
                        git_doctor_error "Could not set origin/HEAD to ${guessed_base}. Fetching remote branch first may be needed."
                    fi
                fi
                ;;
            1)
                if git remote set-head origin "${guessed_base}"; then
                    git_doctor_success "Successfully set origin/HEAD -> origin/${guessed_base}"
                    ((GD_ISSUES_FIXED++)) || true
                fi
                ;;
            2)
                local custom_branch
                read -r -p "Enter default branch name (e.g. main, master, develop): " custom_branch
                if [[ -n "${custom_branch}" ]] && git remote set-head origin "${custom_branch}"; then
                    git_doctor_success "Successfully set origin/HEAD -> origin/${custom_branch}"
                    ((GD_ISSUES_FIXED++)) || true
                fi
                ;;
            3)
                git_doctor_info "Skipped fixing origin/HEAD."
                ;;
        esac
    else
        local current_head
        current_head="$(git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null)"
        git_doctor_success "Remote HEAD symbolic ref is valid: ${current_head}"
    fi
}

# ------------------------------------------------------------------------------
# Check 3: Detached HEAD or Stuck Merge / Rebase / Cherry-Pick State
# ------------------------------------------------------------------------------
git_doctor_check_state_and_conflicts() {
    git_doctor_section "3. Branch State, In-Progress Operations & Merge Conflicts"

    local git_dir
    git_dir="$(git rev-parse --git-dir 2>/dev/null)"

    # Detached HEAD check
    local current_branch
    current_branch="$(git symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
    if [[ -z "${current_branch}" ]]; then
        local sha
        sha="$(git rev-parse --short HEAD 2>/dev/null || echo "unknown")"
        git_doctor_report_issue \
            "Detached HEAD State (at ${sha})" \
            "You are not on any named branch (HEAD points directly to commit ${sha}). Commits made now will be orphaned when you switch branches." \
            "1) Create a new branch here to keep your work: 'git switch -c <new-branch>'. 2) Checkout an existing branch: 'git checkout <branch>'." \
            "Create or switch to a named branch with 'git switch -c recovery-${sha}' so no commits are lost." \
            "Switching away from a detached HEAD without creating a branch will make any new commits unreachable and eventually garbage-collected."

        git_doctor_choose "How would you like to resolve Detached HEAD?" \
            "[Preferred] Create and switch to a new branch at current commit (${sha})" \
            "Switch to an existing branch" \
            "Skip for now"
        local dh_choice=$?
        case ${dh_choice} in
            0)
                local new_br
                read -r -p "Enter new branch name [default: recovery-${sha}]: " new_br
                new_br="${new_br:-recovery-${sha}}"
                if git checkout -b "${new_br}"; then
                    git_doctor_success "Created and switched to branch '${new_br}'."
                    ((GD_ISSUES_FIXED++)) || true
                fi
                ;;
            1)
                git branch -a
                local target_br
                read -r -p "Enter branch name to switch to: " target_br
                if [[ -n "${target_br}" ]] && git checkout "${target_br}"; then
                    git_doctor_success "Switched to branch '${target_br}'."
                    ((GD_ISSUES_FIXED++)) || true
                fi
                ;;
        esac
    else
        git_doctor_success "Current branch: ${current_branch}"
    fi

    # Check for unfinished merge, rebase, or cherry-pick
    if [[ -f "${git_dir}/MERGE_HEAD" ]]; then
        git_doctor_report_issue \
            "Merge in Progress (Unfinished Merge)" \
            "A merge operation is currently paused in progress (${git_dir}/MERGE_HEAD exists), usually due to merge conflicts." \
            "1) Resolve any conflicted files, stage them ('git add <file>'), and complete the merge ('git commit'). 2) Abort the merge and return to pre-merge state ('git merge --abort')." \
            "Inspect conflicted files, resolve conflicts, and complete the merge—or abort if the merge was unintentional." \
            "Running 'git merge --abort' discards any conflict resolutions you have already made during this merge attempt."

        git_doctor_choose "Merge in progress action:" \
            "[Preferred] Inspect & resolve conflicts interactively" \
            "Complete merge now ('git commit --no-edit' if conflicts are already staged)" \
            "Abort merge ('git merge --abort')" \
            "Skip for now"
        case $? in
            0) git_doctor_resolve_conflicts_interactive ;;
            1)
                if git commit --no-edit; then
                    git_doctor_success "Merge committed."
                    ((GD_ISSUES_FIXED++)) || true
                fi
                ;;
            2)
                if git merge --abort; then
                    git_doctor_success "Merge aborted cleanly."
                    ((GD_ISSUES_FIXED++)) || true
                fi
                ;;
        esac
    fi

    if [[ -d "${git_dir}/rebase-merge" || -d "${git_dir}/rebase-apply" ]]; then
        git_doctor_report_issue \
            "Rebase in Progress (Paused Rebase)" \
            "A rebase operation is paused in progress. You cannot switch branches or push normally until it finishes or is aborted." \
            "1) Resolve conflicts, 'git add' files, and run 'git rebase --continue'. 2) Skip current commit with 'git rebase --skip'. 3) Cancel rebase with 'git rebase --abort'." \
            "Resolve conflicts and run 'git rebase --continue', or 'git rebase --abort' to safely restore the branch." \
            "Aborting a rebase discards all progress made during the current rebase session."

        git_doctor_choose "Rebase in progress action:" \
            "[Preferred] Inspect & resolve conflicts, then 'git rebase --continue'" \
            "Continue rebase ('git rebase --continue')" \
            "Abort rebase ('git rebase --abort')" \
            "Skip for now"
        case $? in
            0)
                git_doctor_resolve_conflicts_interactive
                git rebase --continue || true
                ;;
            1) git rebase --continue && ((GD_ISSUES_FIXED++)) || true ;;
            2) git rebase --abort && { git_doctor_success "Rebase aborted."; ((GD_ISSUES_FIXED++)) || true; } ;;
        esac
    fi

    # Check for unmerged/conflicted files in index
    local conflicted_files
    conflicted_files="$(git diff --name-only --diff-filter=U 2>/dev/null || true)"
    if [[ -n "${conflicted_files}" ]]; then
        git_doctor_report_issue \
            "Unresolved Merge Conflicts in Working Tree" \
            "The following files have unresolved conflict markers (<<<<<<<, =======, >>>>>>>):\n$(echo "${conflicted_files}" | sed 's/^/              - /')" \
            "1) Open each file and edit out conflict markers, then 'git add <file>'. 2) Keep current branch version ('git checkout --ours <file>'). 3) Keep incoming branch version ('git checkout --theirs <file>')." \
            "Inspect the conflict diff for each file and choose the correct resolution (manual edit, ours, or theirs), then stage the file." \
            " blindly choosing '--ours' or '--theirs' overwrites changes from the other side of the merge for that entire file."

        if git_doctor_confirm "Launch interactive conflict resolver for conflicted files?"; then
            git_doctor_resolve_conflicts_interactive
        fi
    else
        git_doctor_success "No unresolved merge conflicts in index."
    fi
}

# ------------------------------------------------------------------------------
# Interactive Conflict Resolver Helper
# ------------------------------------------------------------------------------
git_doctor_resolve_conflicts_interactive() {
    local conflicted_files
    conflicted_files="$(git diff --name-only --diff-filter=U 2>/dev/null || true)"
    if [[ -z "${conflicted_files}" ]]; then
        git_doctor_success "No conflicted files found to resolve."
        return 0
    fi

    local file
    while IFS= read -r file; do
        [[ -z "${file}" ]] && continue
        echo -e "\n${GD_BOLD}${GD_YELLOW}Resolving conflict in: ${file}${GD_RESET}"
        git_doctor_choose "Select action for '${file}':" \
            "Show conflict diff ('git diff ${file}')" \
            "Keep OUR version (current branch: 'git checkout --ours ${file} && git add ${file}')" \
            "Keep THEIR version (incoming branch: 'git checkout --theirs ${file} && git add ${file}')" \
            "Open in editor (${EDITOR:-nano/vi}) and stage after saving" \
            "Skip this file"
        local action=$?
        case ${action} in
            0)
                git diff "${file}"
                # Re-prompt for the same file after showing diff
                git_doctor_choose "Now choose resolution for '${file}':" \
                    "Keep OUR version ('--ours')" \
                    "Keep THEIR version ('--theirs')" \
                    "Open in editor (${EDITOR:-vi})" \
                    "Skip this file"
                case $? in
                    0) git checkout --ours "${file}" && git add "${file}" && git_doctor_success "Resolved '${file}' using OURS." && ((GD_ISSUES_FIXED++)) || true ;;
                    1) git checkout --theirs "${file}" && git add "${file}" && git_doctor_success "Resolved '${file}' using THEIRS." && ((GD_ISSUES_FIXED++)) || true ;;
                    2) "${EDITOR:-vi}" "${file}" && git add "${file}" && git_doctor_success "Edited and staged '${file}'." && ((GD_ISSUES_FIXED++)) || true ;;
                esac
                ;;
            1)
                git checkout --ours "${file}" && git add "${file}" && {
                    git_doctor_success "Resolved '${file}' using OUR version."
                    ((GD_ISSUES_FIXED++)) || true
                }
                ;;
            2)
                git checkout --theirs "${file}" && git add "${file}" && {
                    git_doctor_success "Resolved '${file}' using THEIR version."
                    ((GD_ISSUES_FIXED++)) || true
                }
                ;;
            3)
                "${EDITOR:-vi}" "${file}"
                if ! grep -qE '^(<<<<<<<|=======|>>>>>>>)' "${file}" 2>/dev/null; then
                    git add "${file}"
                    git_doctor_success "No conflict markers remain. Staged '${file}'."
                    ((GD_ISSUES_FIXED++)) || true
                else
                    git_doctor_warn "Conflict markers still detected in '${file}'. File not staged."
                fi
                ;;
            4)
                git_doctor_info "Skipped '${file}'."
                ;;
        esac
    done <<< "${conflicted_files}"
}

# ------------------------------------------------------------------------------
# Check 4: Working Tree Cleanliness (Uncommitted Changes Blocking Merge/Pull)
# ------------------------------------------------------------------------------
git_doctor_check_working_tree() {
    git_doctor_section "4. Working Tree & Uncommitted Changes"

    local status_porcelain
    status_porcelain="$(git status --porcelain 2>/dev/null || true)"
    if [[ -z "${status_porcelain}" ]]; then
        git_doctor_success "Working tree is clean."
        return 0
    fi

    local staged_count unstaged_count untracked_count
    staged_count="$(echo "${status_porcelain}" | grep -cE '^[MADRC]' || true)"
    unstaged_count="$(echo "${status_porcelain}" | grep -cE '^.[MD]' || true)"
    untracked_count="$(echo "${status_porcelain}" | grep -cE '^\?\?' || true)"

    if (( staged_count > 0 || unstaged_count > 0 )); then
        git_doctor_report_issue \
            "Uncommitted Local Changes (${staged_count} staged, ${unstaged_count} modified, ${untracked_count} untracked)" \
            "Your working tree has uncommitted modifications. Pulling, rebasing, switching branches, or merging may fail with 'error: Your local changes to the following files would be overwritten by merge'." \
            "1) Commit your changes ('git add -A && git commit -m \"...\"'). 2) Temporarily stash changes ('git stash push -u -m \"git-doctor-backup\"'). 3) Inspect the diff ('git diff')." \
            "Stash changes ('git stash push -u') if you need to pull/merge immediately, or commit them if the work is ready." \
            "Discarding changes ('git reset --hard' or 'git checkout -- .') permanently deletes uncommitted work."

        git_doctor_choose "How would you like to handle uncommitted changes?" \
            "View diff of uncommitted changes ('git status -s' & 'git diff')" \
            "[Preferred for Pull/Merge] Stash changes safely ('git stash push -u -m \"git-doctor-stash\"')" \
            "[Preferred for Push] Stage all and commit ('git add -A && git commit')" \
            "Leave changes as-is (Skip)"
        case $? in
            0)
                git status -s
                git --no-pager diff HEAD
                ;;
            1)
                if git stash push -u -m "git-doctor-stash-$(date +%Y%m%d_%H%M%S)"; then
                    git_doctor_success "Changes stashed safely. Restore anytime with 'git stash pop'."
                    ((GD_ISSUES_FIXED++)) || true
                fi
                ;;
            2)
                local msg
                read -r -p "Enter commit message: " msg
                if [[ -n "${msg}" ]]; then
                    git add -A && git commit -m "${msg}" && {
                        git_doctor_success "Changes committed."
                        ((GD_ISSUES_FIXED++)) || true
                    }
                fi
                ;;
            3)
                git_doctor_info "Kept working tree changes untouched."
                ;;
        esac
    else
        git_doctor_info "Working tree has ${untracked_count} untracked file(s), no modified tracked files."
    fi
}

# ------------------------------------------------------------------------------
# Check 5: Upstream Tracking, Branch Divergence & Push Issues
# ------------------------------------------------------------------------------
git_doctor_check_upstream_and_divergence() {
    git_doctor_section "5. Upstream Tracking, Push Status & Branch Divergence"

    local current_branch
    current_branch="$(git symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
    [[ -z "${current_branch}" ]] && return 0

    local upstream
    upstream="$(git rev-parse --abbrev-ref --symbolic-full-name "@{u}" 2>/dev/null || true)"

    if [[ -z "${upstream}" ]]; then
        git_doctor_report_issue \
            "No Upstream Tracking Branch Configured for '${current_branch}'" \
            "Branch '${current_branch}' has no upstream tracking reference ('fatal: The current branch ${current_branch} has no upstream branch'). Standard 'git push' or 'git pull' will fail without specifying remote and branch." \
            "1) Push and set upstream: 'git push -u origin ${current_branch}'. 2) Link to existing remote branch: 'git branch --set-upstream-to=origin/${current_branch}'." \
            "Run 'git push -u origin ${current_branch}' to publish the branch and configure automatic upstream tracking." \
            "Ensure 'origin' is the remote where you intend to publish '${current_branch}'."

        if git_doctor_confirm "Push '${current_branch}' and set upstream to 'origin/${current_branch}' now?"; then
            if git push -u origin "${current_branch}"; then
                git_doctor_success "Upstream set and branch '${current_branch}' pushed to origin."
                ((GD_ISSUES_FIXED++)) || true
            fi
        fi
        return 0
    fi

    git_doctor_success "Tracking upstream branch: ${upstream}"

    # Compare ahead/behind counts with upstream
    local counts ahead behind
    counts="$(git rev-list --left-right --count "${upstream}...HEAD" 2>/dev/null || echo "0 0")"
    behind="$(echo "${counts}" | awk '{print $1}')"
    ahead="$(echo "${counts}" | awk '{print $2}')"

    if (( behind > 0 && ahead > 0 )); then
        git_doctor_report_issue \
            "Diverged Branch ('${current_branch}' is ${ahead} commit(s) ahead and ${behind} commit(s) behind '${upstream}')" \
            "Your local branch and '${upstream}' have diverged. A normal 'git push' will be rejected with '[rejected] (non-fast-forward) Updates were rejected because the remote contains work that you do not have locally'." \
            "1) Rebase local commits on top of remote: 'git pull --rebase'. 2) Merge remote into local: 'git pull --no-rebase'. 3) Force-with-lease ONLY if you intentionally rewrote history: 'git push --force-with-lease'." \
            "Run 'git pull --rebase' to replay your ${ahead} local commit(s) cleanly on top of '${upstream}', then push." \
            "Never use 'git push --force' on shared branches as it overwrites teammates' commits on '${upstream}'."

        git_doctor_choose "How would you like to synchronize diverged branch '${current_branch}'?" \
            "[Preferred] Rebase onto upstream ('git pull --rebase')" \
            "Merge upstream into local ('git pull --no-rebase')" \
            "View commit divergence log between '${upstream}' and 'HEAD'" \
            "Force push safely with lease ('git push --force-with-lease')" \
            "Skip for now"
        case $? in
            0)
                if git pull --rebase; then
                    git_doctor_success "Rebased cleanly onto ${upstream}."
                    ((GD_ISSUES_FIXED++)) || true
                else
                    git_doctor_warn "Rebase encountered conflicts. Use Git Doctor conflict resolution to finish."
                fi
                ;;
            1)
                if git pull --no-rebase; then
                    git_doctor_success "Merged ${upstream} into ${current_branch}."
                    ((GD_ISSUES_FIXED++)) || true
                fi
                ;;
            2)
                echo -e "\n${GD_BOLD}Commits in ${upstream} not in HEAD:${GD_RESET}"
                git --no-pager log --oneline "HEAD..${upstream}"
                echo -e "\n${GD_BOLD}Commits in HEAD not in ${upstream}:${GD_RESET}"
                git --no-pager log --oneline "${upstream}..HEAD"
                ;;
            3)
                if git_doctor_confirm "Are you sure you want to overwrite '${upstream}' using '--force-with-lease'?"; then
                    git push --force-with-lease && ((GD_ISSUES_FIXED++)) || true
                fi
                ;;
        esac
    elif (( behind > 0 )); then
        git_doctor_report_issue \
            "Branch Behind Remote ('${current_branch}' is ${behind} commit(s) behind '${upstream}')" \
            "Remote branch '${upstream}' has ${behind} new commit(s) that are not in your local branch." \
            "1) Fast-forward local branch: 'git pull --ff-only'. 2) Inspect incoming commits: 'git log HEAD..${upstream}'." \
            "Run 'git pull --ff-only' to safely fast-forward your local branch." \
            "Pulling without reviewing incoming changes may introduce unexpected updates to your local environment."

        if git_doctor_confirm "Fast-forward local branch with 'git pull --ff-only'?"; then
            git pull --ff-only && {
                git_doctor_success "Fast-forwarded '${current_branch}'."
                ((GD_ISSUES_FIXED++)) || true
            }
        fi
    elif (( ahead > 0 )); then
        git_doctor_info "Branch '${current_branch}' is ${ahead} commit(s) ahead of '${upstream}' (unpushed commits)."
        if git_doctor_confirm "Would you like to push your ${ahead} local commit(s) to '${upstream}' now?"; then
            git push && git_doctor_success "Pushed '${current_branch}' to '${upstream}'."
        fi
    else
        git_doctor_success "Branch '${current_branch}' is up-to-date with '${upstream}'."
    fi
}

# ------------------------------------------------------------------------------
# Check 5B: Interactive Remote Connectivity Diagnostics (SSH vs HTTPS / Proxy / TLS)
# ------------------------------------------------------------------------------
GD_CONN_REMOTE=""
GD_CONN_URL=""
GD_CONN_PROTOCOL=""
GD_CONN_USER=""
GD_CONN_HOST=""
GD_CONN_PORT=""
GD_CONN_PATH=""
GD_CONN_SSH_URL=""
GD_CONN_HTTPS_URL=""
GD_SSH_STATUS="UNTESTED"
GD_SSH_DETAIL=""
GD_HTTPS_STATUS="UNTESTED"
GD_HTTPS_DETAIL=""
GD_DNS_DIAGNOSED_HOST=""
GD_DNS_CAUSE=""
declare -a GD_CONN_TARGETS=()
declare -a GD_CONN_RESULTS=()

git_doctor_probe_tcp() {
    local host="$1"
    local port="$2"
    if command -v python3 >/dev/null 2>&1; then
        python3 -c "
import socket, sys
host, port = sys.argv[1], int(sys.argv[2])
try:
    infos = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
except Exception:
    sys.exit(4)
last_rc = 1
for fam, stype, proto, _, sa in infos:
    s = socket.socket(fam, stype, proto)
    s.settimeout(4)
    try:
        s.connect(sa)
        s.close()
        sys.exit(0)
    except ConnectionRefusedError:
        last_rc = 2
    except Exception:
        last_rc = 1
    finally:
        s.close()
sys.exit(last_rc)
" "$host" "$port" 2>/dev/null
        return $?
    elif command -v nc >/dev/null 2>&1; then
        local out rc
        out="$(nc -z -w 4 "$host" "$port" 2>&1)"
        rc=$?
        [[ $rc -eq 0 ]] && return 0
        echo "$out" | grep -qi "refused" && return 2
        return 1
    elif timeout 4 bash -c "exec 3<>/dev/tcp/${host}/${port}" 2>/dev/null; then
        return 0
    fi
    return 1
}

git_doctor_parse_remote_url() {
    local url="$1"
    # Trim leading/trailing whitespace
    url="${url#"${url%%[![:space:]]*}"}"
    url="${url%"${url##*[![:space:]]}"}"

    GD_CONN_URL="$url"
    GD_CONN_PROTOCOL="unknown"
    GD_CONN_USER=""
    GD_CONN_HOST=""
    GD_CONN_PORT=""
    GD_CONN_PATH=""
    GD_CONN_SSH_URL=""
    GD_CONN_HTTPS_URL=""

    if [[ "$url" =~ ^https://([^/@]+@)?([^/:]+)(:([0-9]+))?(/.*)?$ ]]; then
        GD_CONN_PROTOCOL="https"
        GD_CONN_HOST="${BASH_REMATCH[2]}"
        GD_CONN_PORT="${BASH_REMATCH[4]:-443}"
        GD_CONN_PATH="${BASH_REMATCH[5]#/}"
    elif [[ "$url" =~ ^http://([^/@]+@)?([^/:]+)(:([0-9]+))?(/.*)?$ ]]; then
        GD_CONN_PROTOCOL="http"
        GD_CONN_HOST="${BASH_REMATCH[2]}"
        GD_CONN_PORT="${BASH_REMATCH[4]:-80}"
        GD_CONN_PATH="${BASH_REMATCH[5]#/}"
    elif [[ "$url" =~ ^ssh://(([^@]+)@)?([^/:]+)(:([0-9]+))?/(.+)$ ]]; then
        GD_CONN_PROTOCOL="ssh"
        GD_CONN_USER="${BASH_REMATCH[2]:-git}"
        GD_CONN_HOST="${BASH_REMATCH[3]}"
        GD_CONN_PORT="${BASH_REMATCH[5]:-22}"
        GD_CONN_PATH="${BASH_REMATCH[6]}"
    elif [[ "$url" =~ ^(([^@]+)@)?([^/:]+):([0-9]+)$ ]]; then
        # Bare host:port or user@host:port (e.g. github.jaganathan.co.uk:2222)
        GD_CONN_PROTOCOL="hostport"
        GD_CONN_USER="${BASH_REMATCH[2]:-git}"
        GD_CONN_HOST="${BASH_REMATCH[3]}"
        GD_CONN_PORT="${BASH_REMATCH[4]}"
    elif [[ "$url" =~ ^(([^@]+)@)?([^:]+):([^/].*)$ ]]; then
        GD_CONN_PROTOCOL="ssh"
        GD_CONN_USER="${BASH_REMATCH[2]:-git}"
        GD_CONN_HOST="${BASH_REMATCH[3]}"
        GD_CONN_PORT="22"
        GD_CONN_PATH="${BASH_REMATCH[4]}"
    elif [[ "$url" =~ ^git://([^/:]+)(:([0-9]+))?/(.+)$ ]]; then
        GD_CONN_PROTOCOL="git"
        GD_CONN_HOST="${BASH_REMATCH[1]}"
        GD_CONN_PORT="${BASH_REMATCH[3]:-9418}"
        GD_CONN_PATH="${BASH_REMATCH[4]}"
    elif [[ "$url" =~ ^(/|\.|file://) ]]; then
        GD_CONN_PROTOCOL="file"
    elif [[ "$url" =~ ^[^/:[:space:]]+$ ]]; then
        # Bare hostname or IP (e.g. github.com)
        GD_CONN_PROTOCOL="host"
        GD_CONN_USER="git"
        GD_CONN_HOST="$url"
        GD_CONN_PORT=""
    fi

    if [[ -n "$GD_CONN_HOST" && -n "$GD_CONN_PATH" ]]; then
        local clean_path="${GD_CONN_PATH#/}"
        if [[ "$GD_CONN_PROTOCOL" == "ssh" && -n "$GD_CONN_PORT" && "$GD_CONN_PORT" != "22" ]]; then
            GD_CONN_SSH_URL="ssh://${GD_CONN_USER:-git}@${GD_CONN_HOST}:${GD_CONN_PORT}/${clean_path}"
        else
            GD_CONN_SSH_URL="git@${GD_CONN_HOST}:${clean_path}"
        fi
        if [[ "$GD_CONN_PROTOCOL" == "https" && -n "$GD_CONN_PORT" && "$GD_CONN_PORT" != "443" ]]; then
            GD_CONN_HTTPS_URL="https://${GD_CONN_HOST}:${GD_CONN_PORT}/${clean_path}"
        else
            GD_CONN_HTTPS_URL="https://${GD_CONN_HOST}/${clean_path}"
        fi
    fi
}

git_doctor_check_url_rewrites() {
    local rewrites
    rewrites="$(git config --get-regexp '^url\..*\.(insteadOf|pushInsteadOf)$' 2>/dev/null || true)"
    if [[ -n "$rewrites" ]]; then
        git_doctor_warn "Git URL rewrite rules ('url.*.insteadOf') are active:"
        echo "$rewrites" | sed 's/^/         /'
        git_doctor_info "These rules silently rewrite remote URLs (e.g., HTTPS <-> SSH) during fetch/push."
    fi
}

git_doctor_select_remote() {
    GD_CONN_REMOTE=""
    if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        return 1
    fi

    local -a remotes=()
    local r
    while IFS= read -r r; do
        [[ -n "$r" ]] && remotes+=("$r")
    done < <(git remote 2>/dev/null || true)

    if (( ${#remotes[@]} == 0 )); then
        return 1
    elif (( ${#remotes[@]} == 1 )) || [[ "${GD_AUTO_MODE}" == "true" ]]; then
        for r in "${remotes[@]}"; do
            if [[ "$r" == "origin" ]]; then
                GD_CONN_REMOTE="origin"
                return 0
            fi
        done
        GD_CONN_REMOTE="${remotes[0]}"
        return 0
    fi

    git_doctor_choose "Select which Git remote to diagnose:" "${remotes[@]}"
    local idx=$?
    GD_CONN_REMOTE="${remotes[$idx]}"
    return 0
}

git_doctor_diagnose_dns() {
    local host="$1"
    if [[ "$GD_DNS_DIAGNOSED_HOST" == "$host" ]]; then
        return 0
    fi
    GD_DNS_DIAGNOSED_HOST="$host"
    GD_DNS_CAUSE=""

    echo -e "\n${GD_BOLD}${GD_YELLOW}[DNS Deep Diagnosis]${GD_RESET} Investigating why '${host}' did not resolve..."

    # 1. Check /etc/hosts
    if [[ -f /etc/hosts ]] && grep -qiF "$host" /etc/hosts 2>/dev/null; then
        git_doctor_info "Found '${host}' in /etc/hosts: $(grep -iF "$host" /etc/hosts | head -n1)"
    else
        git_doctor_info "Not found in /etc/hosts."
    fi

    # 2. Check configured DNS servers
    if [[ -f /etc/resolv.conf ]]; then
        local ns_list
        ns_list="$(awk '/^nameserver /{printf $2" "}' /etc/resolv.conf 2>/dev/null || true)"
        git_doctor_info "System DNS nameserver(s): ${ns_list:-<none in /etc/resolv.conf>}"
    fi

    # 3. Test if general internet DNS works (e.g. github.com)
    local general_dns_ok=false
    if command -v getent >/dev/null 2>&1 && getent ahosts "github.com" >/dev/null 2>&1; then
        general_dns_ok=true
    elif command -v python3 >/dev/null 2>&1 && python3 -c "import socket; socket.getaddrinfo('github.com', 443)" >/dev/null 2>&1; then
        general_dns_ok=true
    fi

    if [[ "$general_dns_ok" == false ]]; then
        GD_DNS_CAUSE="General DNS is down (even 'github.com' failed to resolve). Check your internet, Wi-Fi, VPN, or /etc/resolv.conf."
        git_doctor_error "$GD_DNS_CAUSE"
        return 0
    fi
    git_doctor_success "General DNS works ('github.com' resolves), so the issue is specific to '${host}'."

    # 4. Query public DNS (1.1.1.1) and parent domain if dig/nslookup is available
    local parent_domain=""
    if [[ "$host" == *.*.* ]]; then
        parent_domain="${host#*.}"
    fi

    if command -v dig >/dev/null 2>&1; then
        local dig_pub
        dig_pub="$(dig +short +time=2 +tries=1 @1.1.1.1 "$host" 2>/dev/null || true)"
        if [[ -n "$dig_pub" ]]; then
            GD_DNS_CAUSE="Local/VPN DNS did not resolve '${host}', but public DNS (1.1.1.1) returned: ${dig_pub}. Flush local DNS cache or check split-DNS/resolv.conf."
            git_doctor_warn "$GD_DNS_CAUSE"
            return 0
        fi
        if [[ -n "$parent_domain" ]]; then
            local parent_ns
            parent_ns="$(dig +short +time=2 +tries=1 @1.1.1.1 NS "$parent_domain" 2>/dev/null | head -n1 || true)"
            if [[ -z "$parent_ns" ]]; then
                GD_DNS_CAUSE="Parent domain '${parent_domain}' has NO public DNS records (NXDOMAIN). Likely a typo in '${host}', or an internal-only/VPN domain."
            else
                GD_DNS_CAUSE="Parent domain '${parent_domain}' exists (NS: ${parent_ns}), but subdomain '${host}' has no public DNS record (typo, missing A/CNAME record, or VPN-only host)."
            fi
            git_doctor_warn "$GD_DNS_CAUSE"
            return 0
        fi
    elif command -v nslookup >/dev/null 2>&1; then
        local ns_out
        ns_out="$(nslookup -timeout=2 "$host" 1.1.1.1 2>&1 || true)"
        if echo "$ns_out" | grep -qi "NXDOMAIN\|can't find"; then
            GD_DNS_CAUSE="DNS returned NXDOMAIN for '${host}' (domain/subdomain does not exist publicly — check for a typo, or connect your VPN if it is an internal host)."
            git_doctor_warn "$GD_DNS_CAUSE"
            return 0
        fi
    fi

    GD_DNS_CAUSE="'${host}' does not resolve in DNS. Common causes: (1) typo in hostname, (2) internal/private host requiring VPN or /etc/hosts, or (3) missing DNS A/CNAME record."
    git_doctor_warn "$GD_DNS_CAUSE"
}

git_doctor_diagnose_ssh() {
    local host="$1"
    local port="${2:-22}"
    local user="${3:-git}"
    local ssh_url="$4"

    GD_SSH_STATUS="FAIL"
    GD_SSH_DETAIL="Not tested"

    echo -e "\n${GD_BOLD}${GD_CYAN}[SSH Transport Check]${GD_RESET} ${user}@${host}:${port}"
    if ! command -v ssh >/dev/null 2>&1; then
        GD_SSH_DETAIL="ssh client not installed"
        git_doctor_error "OpenSSH client ('ssh') is not installed."
        return 1
    fi

    local git_ssh_cmd
    git_ssh_cmd="${GIT_SSH_COMMAND:-$(git config --get core.sshCommand 2>/dev/null || true)}"
    if [[ -n "$git_ssh_cmd" ]]; then
        git_doctor_info "Custom SSH command active: ${git_ssh_cmd}"
    fi

    # Resolve effective host/port/user via ssh -G (preserving explicit port)
    local effective_host="$host" effective_port="$port" effective_user="$user"
    local ssh_g
    ssh_g="$(ssh -G -p "$port" "$host" 2>/dev/null || true)"
    if [[ -n "$ssh_g" ]]; then
        effective_host="$(printf "%s\n" "$ssh_g" | awk '/^hostname /{print $2; exit}')"
        effective_port="$(printf "%s\n" "$ssh_g" | awk '/^port /{print $2; exit}')"
        if [[ -z "$user" ]]; then
            effective_user="$(printf "%s\n" "$ssh_g" | awk '/^user /{print $2; exit}')"
        fi
        if [[ "$effective_host" != "$host" || "$effective_port" != "$port" ]]; then
            git_doctor_info "Resolved via ~/.ssh/config: ${effective_user}@${effective_host}:${effective_port}"
        fi
    fi

    # Check ssh-agent keys
    if ssh-add -l >/dev/null 2>&1; then
        local key_cnt
        key_cnt="$(ssh-add -l 2>/dev/null | wc -l | tr -d ' ')"
        git_doctor_success "ssh-agent has ${key_cnt} key(s) loaded."
    else
        git_doctor_warn "No keys loaded in ssh-agent (passphrase-protected keys may fail in non-interactive Git)."
    fi

    # TCP reachability check
    git_doctor_probe_tcp "$effective_host" "$effective_port"
    local tcp_rc=$?
    if [[ $tcp_rc -eq 4 ]]; then
        GD_SSH_DETAIL="DNS resolution failed for ${effective_host}"
        git_doctor_error "DNS could not resolve '${effective_host}'."
        git_doctor_diagnose_dns "$effective_host"
        return 1
    elif [[ $tcp_rc -eq 2 ]]; then
        GD_SSH_DETAIL="Connection refused on ${effective_host}:${effective_port}"
        git_doctor_error "TCP port ${effective_port} on ${effective_host} REFUSED connection."
        return 1
    elif [[ $tcp_rc -ne 0 ]]; then
        GD_SSH_DETAIL="TCP port ${effective_port} timed out (blocked by firewall/ISP/VPN)"
        git_doctor_error "TCP port ${effective_port} on ${effective_host} TIMED OUT."

        # GitHub alt-port 443 check
        if [[ "$host" == "github.com" && "$effective_port" == "22" ]]; then
            git_doctor_info "Testing GitHub SSH over port 443 (ssh.github.com:443)..."
            if git_doctor_probe_tcp "ssh.github.com" "443"; then
                git_doctor_success "ssh.github.com:443 IS reachable! Port 22 is blocked on your network."
                GD_SSH_DETAIL="Port 22 blocked, but ssh.github.com:443 is open"
                if [[ "${GD_AUTO_MODE}" != "true" ]] && git_doctor_confirm "Configure ~/.ssh/config to use ssh.github.com:443 for github.com?"; then
                    mkdir -p -m 700 "$HOME/.ssh"
                    touch "$HOME/.ssh/config"
                    chmod 600 "$HOME/.ssh/config"
                    {
                        echo ""
                        echo "# Added by git-doctor.sh (port 22 blocked)"
                        echo "Host github.com"
                        echo "    Hostname ssh.github.com"
                        echo "    Port 443"
                        echo "    User git"
                    } >> "$HOME/.ssh/config"
                    git_doctor_success "Updated ~/.ssh/config to route github.com SSH over port 443."
                    ((GD_ISSUES_FIXED++)) || true
                fi
            fi
        fi
        return 1
    fi
    git_doctor_success "TCP port ${effective_port} on ${effective_host} is reachable."

    # Non-destructive SSH handshake & auth test
    local ssh_out ssh_rc=0
    ssh_out="$(ssh -T -p "$effective_port" -o BatchMode=yes -o ConnectTimeout=6 "${effective_user}@${effective_host}" 2>&1)" || ssh_rc=$?

    if echo "$ssh_out" | grep -qiE "successfully authenticated|Welcome to GitLab|Hi .+! You've successfully"; then
        GD_SSH_STATUS="OK"
        GD_SSH_DETAIL="Authenticated successfully"
        git_doctor_success "SSH handshake & authentication succeeded!"
        return 0
    elif echo "$ssh_out" | grep -qiE "Permission denied \(publickey"; then
        GD_SSH_STATUS="AUTH_FAIL"
        GD_SSH_DETAIL="Permission denied (publickey)"
        git_doctor_error "SSH connected, but server rejected your public key ('Permission denied (publickey)')."
        return 1
    elif echo "$ssh_out" | grep -qiE "Host key verification failed|REMOTE HOST IDENTIFICATION HAS CHANGED"; then
        GD_SSH_STATUS="HOSTKEY_FAIL"
        GD_SSH_DETAIL="Host key verification failed"
        git_doctor_error "SSH host key verification failed for ${effective_host}."
        return 1
    elif [[ -n "$ssh_url" ]] && GIT_TERMINAL_PROMPT=0 git ls-remote --heads "$ssh_url" >/dev/null 2>&1; then
        GD_SSH_STATUS="OK"
        GD_SSH_DETAIL="git ls-remote over SSH succeeded"
        git_doctor_success "Git over SSH ('git ls-remote') succeeded!"
        return 0
    else
        GD_SSH_STATUS="FAIL"
        GD_SSH_DETAIL="SSH handshake failed (exit $ssh_rc)"
        git_doctor_warn "SSH test returned exit ${ssh_rc}: $(printf "%s" "$ssh_out" | head -n 2 | tr '\n' ' ')"
        return 1
    fi
}

git_doctor_diagnose_https() {
    local host="$1"
    local port="${2:-443}"
    local https_url="$3"

    GD_HTTPS_STATUS="FAIL"
    GD_HTTPS_DETAIL="Not tested"

    echo -e "\n${GD_BOLD}${GD_CYAN}[HTTPS Transport Check]${GD_RESET} https://${host}:${port}"

    # Check proxy settings
    local env_proxy git_http_proxy git_https_proxy
    env_proxy="${HTTPS_PROXY:-${https_proxy:-${HTTP_PROXY:-${http_proxy:-}}}}"
    git_http_proxy="$(git config --get http.proxy 2>/dev/null || true)"
    git_https_proxy="$(git config --get https.proxy 2>/dev/null || true)"
    if [[ -n "$env_proxy" || -n "$git_http_proxy" || -n "$git_https_proxy" ]]; then
        git_doctor_info "Proxy detected: env='${env_proxy:-none}', git http.proxy='${git_http_proxy:-none}', https.proxy='${git_https_proxy:-none}'"
    fi

    # Check SSL config
    local ssl_verify ssl_cainfo
    ssl_verify="$(git config --get http.sslVerify 2>/dev/null || echo "true")"
    ssl_cainfo="$(git config --get http.sslCAInfo 2>/dev/null || true)"
    if [[ "$ssl_verify" == "false" ]]; then
        git_doctor_warn "Git 'http.sslVerify' is set to false (TLS certificates are not verified)."
    fi
    if [[ -n "$ssl_cainfo" && ! -f "$ssl_cainfo" ]]; then
        GD_HTTPS_STATUS="TLS_FAIL"
        GD_HTTPS_DETAIL="http.sslCAInfo points to missing file: $ssl_cainfo"
        git_doctor_error "Git 'http.sslCAInfo' points to a missing file: ${ssl_cainfo}"
        return 1
    fi

    # Check TCP reachability when no proxy is configured
    if [[ -z "$env_proxy" && -z "$git_https_proxy" && -z "$git_http_proxy" ]]; then
        git_doctor_probe_tcp "$host" "$port"
        local tcp_rc=$?
        if [[ $tcp_rc -eq 4 ]]; then
            GD_HTTPS_DETAIL="DNS resolution failed for ${host}"
            git_doctor_error "DNS could not resolve '${host}'."
            git_doctor_diagnose_dns "$host"
            return 1
        elif [[ $tcp_rc -eq 2 ]]; then
            GD_HTTPS_DETAIL="Connection refused on ${host}:${port}"
            git_doctor_error "TCP port ${port} on ${host} REFUSED connection."
            return 1
        elif [[ $tcp_rc -ne 0 ]]; then
            GD_HTTPS_DETAIL="TCP port ${port} timed out"
            git_doctor_error "TCP port ${port} on ${host} TIMED OUT."
            return 1
        fi
        git_doctor_success "TCP port ${port} on ${host} is reachable."
    fi

    # Check TLS handshake via curl if available
    if command -v curl >/dev/null 2>&1; then
        local curl_err curl_rc=0
        curl_err="$(curl -fsSIL --connect-timeout 5 "https://${host}:${port}/" 2>&1 >/dev/null)" || curl_rc=$?
        if [[ $curl_rc -eq 60 || $curl_rc -eq 35 || $curl_rc -eq 77 ]]; then
            GD_HTTPS_STATUS="TLS_FAIL"
            GD_HTTPS_DETAIL="TLS/SSL certificate error (curl exit $curl_rc)"
            git_doctor_error "TLS/SSL handshake failed: ${curl_err}"
            return 1
        fi
    fi

    # Check credential helper & gh auth
    local cred_helper
    cred_helper="$(git config --get credential.helper 2>/dev/null || true)"
    git_doctor_info "Git credential.helper: ${cred_helper:-<none configured>}"
    if [[ "$host" == "github.com" ]] && command -v gh >/dev/null 2>&1; then
        if gh auth status >/dev/null 2>&1; then
            git_doctor_success "GitHub CLI ('gh') is authenticated."
        else
            git_doctor_warn "GitHub CLI ('gh') is not authenticated."
        fi
    fi

    # Test actual Git over HTTPS
    if [[ -n "$https_url" ]]; then
        local ls_out ls_rc=0
        if command -v timeout >/dev/null 2>&1; then
            ls_out="$(GIT_TERMINAL_PROMPT=0 timeout 8 git ls-remote --heads "$https_url" 2>&1)" || ls_rc=$?
        else
            ls_out="$(GIT_TERMINAL_PROMPT=0 git ls-remote --heads "$https_url" 2>&1)" || ls_rc=$?
        fi

        if [[ $ls_rc -eq 0 ]]; then
            GD_HTTPS_STATUS="OK"
            GD_HTTPS_DETAIL="git ls-remote over HTTPS succeeded"
            git_doctor_success "Git over HTTPS ('git ls-remote') succeeded!"
            return 0
        elif echo "$ls_out" | grep -qiE "Authentication failed|could not read Username|401|403|Repository not found"; then
            GD_HTTPS_STATUS="AUTH_FAIL"
            GD_HTTPS_DETAIL="HTTPS authentication failed (token/credential helper needed)"
            git_doctor_error "HTTPS connected, but Git authentication failed."
            return 1
        elif echo "$ls_out" | grep -qiE "SSL certificate|unable to get local issuer|certificate verify failed"; then
            GD_HTTPS_STATUS="TLS_FAIL"
            GD_HTTPS_DETAIL="SSL certificate verification failed"
            git_doctor_error "HTTPS failed due to SSL certificate verification error."
            return 1
        else
            GD_HTTPS_STATUS="FAIL"
            GD_HTTPS_DETAIL="git ls-remote failed (exit $ls_rc)"
            git_doctor_warn "Git over HTTPS failed: $(printf "%s" "$ls_out" | head -n 2 | tr '\n' ' ')"
            return 1
        fi
    fi

    GD_HTTPS_STATUS="OK"
    GD_HTTPS_DETAIL="TCP/TLS reachable"
    return 0
}

git_doctor_add_conn_targets() {
    local raw="$1"
    local normalized="${raw//,/ }"
    local item
    for item in $normalized; do
        [[ -n "$item" ]] && GD_CONN_TARGETS+=("$item")
    done
}

git_doctor_test_single_target() {
    local target_url="$1"
    local remote_name="${2:-}"

    echo -e "\n${GD_BOLD}${GD_BLUE}>>> Target: ${target_url}${remote_name:+ (remote: $remote_name)}${GD_RESET}"

    git_doctor_parse_remote_url "$target_url"
    if [[ "$GD_CONN_PROTOCOL" == "file" ]]; then
        git_doctor_success "Remote is a local filesystem path (${target_url}); no network transport needed."
        GD_CONN_RESULTS+=("${target_url}"$'\x1f'"local-file"$'\x1f'"-"$'\x1f'"N/A"$'\x1f'"-"$'\x1f'"N/A"$'\x1f'"LOCAL_OK")
        return 0
    elif [[ -z "$GD_CONN_HOST" ]]; then
        git_doctor_warn "Could not parse hostname from target: ${target_url}"
        GD_CONN_RESULTS+=("${target_url}"$'\x1f'"invalid"$'\x1f'"-"$'\x1f'"FAIL"$'\x1f'"-"$'\x1f'"FAIL"$'\x1f'"PARSE_ERR")
        return 1
    fi

    git_doctor_info "Detected: protocol=${GD_CONN_PROTOCOL}, host=${GD_CONN_HOST}${GD_CONN_PORT:+, port=$GD_CONN_PORT}"

    local ssh_port="22"
    if [[ ( "$GD_CONN_PROTOCOL" == "ssh" || "$GD_CONN_PROTOCOL" == "hostport" ) && -n "$GD_CONN_PORT" ]]; then
        ssh_port="$GD_CONN_PORT"
    fi
    local https_port="443"
    if [[ "$GD_CONN_PROTOCOL" == "https" && -n "$GD_CONN_PORT" ]]; then
        https_port="$GD_CONN_PORT"
    fi

    git_doctor_diagnose_ssh "$GD_CONN_HOST" "$ssh_port" "${GD_CONN_USER:-git}" "$GD_CONN_SSH_URL" || true
    git_doctor_diagnose_https "$GD_CONN_HOST" "$https_port" "$GD_CONN_HTTPS_URL" || true

    local verdict="BOTH_FAIL"
    if [[ "$GD_SSH_STATUS" == "OK" && "$GD_HTTPS_STATUS" == "OK" ]]; then
        verdict="BOTH_OK"
    elif [[ "$GD_SSH_STATUS" == "OK" ]]; then
        verdict="SSH_ONLY"
    elif [[ "$GD_HTTPS_STATUS" == "OK" ]]; then
        verdict="HTTPS_ONLY"
    fi

    GD_CONN_RESULTS+=("${target_url}"$'\x1f'"${GD_CONN_HOST}"$'\x1f'"${ssh_port}"$'\x1f'"${GD_SSH_STATUS}"$'\x1f'"${https_port}"$'\x1f'"${GD_HTTPS_STATUS}"$'\x1f'"${verdict}")

    echo -e "\n${GD_BOLD}Connectivity Comparison (${GD_CONN_HOST}):${GD_RESET}"
    echo -e "  • Active Protocol        : ${GD_BOLD}${GD_CONN_PROTOCOL}${GD_RESET}"
    echo -e "  • SSH   (${GD_CONN_HOST}:${ssh_port})   : ${GD_BOLD}${GD_SSH_STATUS}${GD_RESET} — ${GD_SSH_DETAIL}"
    echo -e "  • HTTPS (${GD_CONN_HOST}:${https_port})  : ${GD_BOLD}${GD_HTTPS_STATUS}${GD_RESET} — ${GD_HTTPS_DETAIL}"

    # Offer protocol switch if diagnosing an actual Git remote and the other transport works
    if [[ -n "$remote_name" ]]; then
        if [[ "$GD_CONN_PROTOCOL" == "ssh" && "$GD_SSH_STATUS" != "OK" && "$GD_HTTPS_STATUS" == "OK" && -n "$GD_CONN_HTTPS_URL" ]]; then
            git_doctor_report_issue \
                "SSH Connectivity Failed While HTTPS Works (${remote_name})" \
                "Remote '${remote_name}' uses SSH (${target_url}), which failed (${GD_SSH_DETAIL}), while HTTPS (${GD_CONN_HTTPS_URL}) succeeded." \
                "1) Switch remote '${remote_name}' to HTTPS ('git remote set-url ${remote_name} ${GD_CONN_HTTPS_URL}'). 2) Fix your SSH key/firewall and keep SSH." \
                "Switch '${remote_name}' to HTTPS if port ${ssh_port} or SSH keys are blocked in this environment." \
                "HTTPS requires a credential helper or personal access token for private repositories."
            if git_doctor_confirm "Switch remote '${remote_name}' from SSH to HTTPS (${GD_CONN_HTTPS_URL})?"; then
                git remote set-url "$remote_name" "$GD_CONN_HTTPS_URL" && {
                    git_doctor_success "Switched '${remote_name}' -> ${GD_CONN_HTTPS_URL}"
                    ((GD_ISSUES_FIXED++)) || true
                }
            fi
        elif [[ ( "$GD_CONN_PROTOCOL" == "https" || "$GD_CONN_PROTOCOL" == "http" ) && "$GD_HTTPS_STATUS" != "OK" && "$GD_SSH_STATUS" == "OK" && -n "$GD_CONN_SSH_URL" ]]; then
            git_doctor_report_issue \
                "HTTPS Connectivity Failed While SSH Works (${remote_name})" \
                "Remote '${remote_name}' uses ${GD_CONN_PROTOCOL} (${target_url}), which failed (${GD_HTTPS_DETAIL}), while SSH (${GD_CONN_SSH_URL}) succeeded." \
                "1) Switch remote '${remote_name}' to SSH ('git remote set-url ${remote_name} ${GD_CONN_SSH_URL}'). 2) Configure HTTPS proxy/CA/credentials." \
                "Switch '${remote_name}' to SSH since your SSH key authentication is already working." \
                "Ensure any CI or IDE tools using this repo also have access to your SSH key."
            if git_doctor_confirm "Switch remote '${remote_name}' from ${GD_CONN_PROTOCOL} to SSH (${GD_CONN_SSH_URL})?"; then
                git remote set-url "$remote_name" "$GD_CONN_SSH_URL" && {
                    git_doctor_success "Switched '${remote_name}' -> ${GD_CONN_SSH_URL}"
                    ((GD_ISSUES_FIXED++)) || true
                }
            fi
        fi
    fi

    if [[ "$GD_SSH_STATUS" != "OK" && "$GD_HTTPS_STATUS" != "OK" ]]; then
        if [[ -n "$GD_DNS_CAUSE" && "$GD_DNS_DIAGNOSED_HOST" == "$GD_CONN_HOST" ]]; then
            git_doctor_report_issue \
                "DNS Resolution Failed for '${GD_CONN_HOST}'" \
                "${GD_DNS_CAUSE}" \
                "1) Double-check the spelling of '${GD_CONN_HOST}' (e.g., check for transposed letters).\n            2) If this is a private/company Git server, connect your VPN or add an IP mapping in /etc/hosts or ~/.ssh/config (Host ${GD_CONN_HOST} -> Hostname <IP>).\n            3) Test connectivity directly with the server's IP: git-doctor.sh --connectivity <IP>:${ssh_port}" \
                "Verify the exact hostname spelling, or connect via VPN / test the server's numeric IP address directly." \
                "Do not add untrusted or guessed IP addresses to /etc/hosts."
            if [[ "${GD_AUTO_MODE}" != "true" ]] && git_doctor_confirm "Would you like to test with a corrected hostname or direct IP:port now?"; then
                local retry_target
                read -r -p "Enter corrected host/IP (e.g. 192.168.1.10:${ssh_port}): " retry_target
                if [[ -n "$retry_target" ]]; then
                    git_doctor_test_single_target "$retry_target" "$remote_name"
                fi
            fi
        else
            git_doctor_report_issue \
                "Both SSH and HTTPS Connectivity Failed for '${GD_CONN_HOST}'" \
                "Neither SSH (${GD_SSH_DETAIL}) nor HTTPS (${GD_HTTPS_DETAIL}) could connect cleanly to ${GD_CONN_HOST}." \
                "1) Check your internet/VPN/DNS connection. 2) For SSH: verify ssh-agent and public key upload. 3) For HTTPS: verify proxy/CA certs and 'gh auth login' or credential helper." \
                "Resolve network/DNS/proxy reachability first, then configure either SSH keys or HTTPS token credentials." \
                "Disabling 'http.sslVerify' globally is insecure; prefer setting 'http.sslCAInfo' to your corporate/custom CA bundle."
        fi
    fi
}

git_doctor_print_connectivity_matrix() {
    if (( ${#GD_CONN_RESULTS[@]} <= 1 )); then
        return 0
    fi

    echo -e "\n${GD_BOLD}${GD_CYAN}==============================================================================${GD_RESET}"
    echo -e "${GD_BOLD}${GD_CYAN}  Multi-Host Connectivity Matrix (${#GD_CONN_RESULTS[@]} targets tested)${GD_RESET}"
    echo -e "${GD_BOLD}${GD_CYAN}==============================================================================${GD_RESET}"
    printf "  %-30s %-18s %-18s %-12s\n" "TARGET" "SSH (PORT:STATUS)" "HTTPS (PORT:STATUS)" "VERDICT"
    printf "  %-30s %-18s %-18s %-12s\n" "------------------------------" "------------------" "-------------------" "------------"

    local row target host s_port s_stat h_port h_stat verdict
    for row in "${GD_CONN_RESULTS[@]}"; do
        IFS=$'\x1f' read -r target host s_port s_stat h_port h_stat verdict <<< "$row"
        local disp_target="$target"
        if (( ${#disp_target} > 28 )); then
            disp_target="${disp_target:0:25}..."
        fi
        printf "  %-30s %-18s %-18s %-12s\n" \
            "$disp_target" \
            "${s_port}:${s_stat}" \
            "${h_port}:${h_stat}" \
            "$verdict"
    done
    echo -e "${GD_BOLD}${GD_CYAN}==============================================================================${GD_RESET}"
}

git_doctor_check_connectivity() {
    git_doctor_section "Remote Connectivity Diagnostics (SSH vs HTTPS / Proxy / TLS)"

    git_doctor_check_url_rewrites
    GD_CONN_RESULTS=()

    # 1. Explicit targets passed via --hosts / --host
    if (( ${#GD_CONN_TARGETS[@]} > 0 )); then
        local t
        for t in "${GD_CONN_TARGETS[@]}"; do
            git_doctor_test_single_target "$t" ""
        done
        git_doctor_print_connectivity_matrix
        return 0
    fi

    # 2. Auto-mode or non-interactive: test configured remotes (or origin)
    local -a remotes=()
    if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        local r
        while IFS= read -r r; do
            [[ -n "$r" ]] && remotes+=("$r")
        done < <(git remote 2>/dev/null || true)
    fi

    if [[ "${GD_AUTO_MODE}" == "true" ]]; then
        if (( ${#remotes[@]} > 0 )); then
            local r url
            for r in "${remotes[@]}"; do
                url="$(git remote get-url "$r" 2>/dev/null || true)"
                [[ -n "$url" ]] && git_doctor_test_single_target "$url" "$r"
            done
            git_doctor_print_connectivity_matrix
        else
            git_doctor_warn "No Git remotes configured and no --hosts specified."
        fi
        return 0
    fi

    # 3. Interactive mode
    if (( ${#remotes[@]} > 0 )); then
        git_doctor_choose "What would you like to test connectivity for?" \
            "Test configured Git remote(s) in this repo (${remotes[*]})" \
            "Enter one or more custom hosts/URLs (e.g. github.com, github.jaganathan.co.uk:2222)" \
            "Test BOTH configured remotes AND custom hosts/URLs"
        local conn_choice=$?
        case $conn_choice in
            0)
                if (( ${#remotes[@]} == 1 )); then
                    local url
                    url="$(git remote get-url "${remotes[0]}" 2>/dev/null || true)"
                    git_doctor_test_single_target "$url" "${remotes[0]}"
                else
                    local r url
                    for r in "${remotes[@]}"; do
                        url="$(git remote get-url "$r" 2>/dev/null || true)"
                        [[ -n "$url" ]] && git_doctor_test_single_target "$url" "$r"
                    done
                fi
                ;;
            1)
                local raw_hosts
                read -r -p "Enter host(s) or URL(s) separated by commas or spaces: " raw_hosts
                git_doctor_add_conn_targets "$raw_hosts"
                local t
                for t in "${GD_CONN_TARGETS[@]}"; do
                    git_doctor_test_single_target "$t" ""
                done
                ;;
            2)
                local r url raw_hosts t
                for r in "${remotes[@]}"; do
                    url="$(git remote get-url "$r" 2>/dev/null || true)"
                    [[ -n "$url" ]] && git_doctor_test_single_target "$url" "$r"
                done
                read -r -p "Enter additional host(s) or URL(s) separated by commas or spaces: " raw_hosts
                git_doctor_add_conn_targets "$raw_hosts"
                for t in "${GD_CONN_TARGETS[@]}"; do
                    git_doctor_test_single_target "$t" ""
                done
                ;;
        esac
    else
        git_doctor_warn "No Git remote found in current directory."
        local raw_hosts
        read -r -p "Enter host(s) or URL(s) to test (e.g. github.com, github.jaganathan.co.uk:2222): " raw_hosts
        git_doctor_add_conn_targets "$raw_hosts"
        local t
        for t in "${GD_CONN_TARGETS[@]}"; do
            git_doctor_test_single_target "$t" ""
        done
    fi

    git_doctor_print_connectivity_matrix
}

# ------------------------------------------------------------------------------
# Check 6: GitHub PR & Merge Diagnostics (Including GraphQL Auto-Merge Issue)
# ------------------------------------------------------------------------------
git_doctor_check_github_pr() {
    git_doctor_section "6. Pull Request & Merge Diagnostics (GitHub CLI / PR Status)"

    if ! command -v gh >/dev/null 2>&1; then
        git_doctor_info "GitHub CLI ('gh') is not installed. Skipping live GitHub PR query (use --analyze-log to diagnose PR logs)."
        return 0
    fi

    local current_branch
    current_branch="$(git symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
    [[ -z "${current_branch}" ]] && return 0

    local pr_json
    pr_json="$(gh pr view "${current_branch}" --json number,state,mergeStateStatus,mergeable,baseRefName,url,title 2>/dev/null || true)"
    if [[ -z "${pr_json}" ]]; then
        git_doctor_info "No active Pull Request found for branch '${current_branch}'."
        return 0
    fi

    local pr_num pr_state pr_mergeable pr_merge_status pr_base pr_url
    if command -v jq >/dev/null 2>&1; then
        pr_num="$(echo "${pr_json}" | jq -r '.number')"
        pr_state="$(echo "${pr_json}" | jq -r '.state')"
        pr_mergeable="$(echo "${pr_json}" | jq -r '.mergeable')"
        pr_merge_status="$(echo "${pr_json}" | jq -r '.mergeStateStatus')"
        pr_base="$(echo "${pr_json}" | jq -r '.baseRefName')"
        pr_url="$(echo "${pr_json}" | jq -r '.url')"
    else
        pr_num="$(echo "${pr_json}" | sed -n 's/.*"number":\([0-9]*\).*/\1/p')"
        pr_state="$(echo "${pr_json}" | sed -n 's/.*"state":"\([^"]*\)".*/\1/p')"
        pr_mergeable="$(echo "${pr_json}" | sed -n 's/.*"mergeable":"\([^"]*\)".*/\1/p')"
        pr_merge_status="$(echo "${pr_json}" | sed -n 's/.*"mergeStateStatus":"\([^"]*\)".*/\1/p')"
        pr_base="$(echo "${pr_json}" | sed -n 's/.*"baseRefName":"\([^"]*\)".*/\1/p')"
        pr_url="$(echo "${pr_json}" | sed -n 's/.*"url":"\([^"]*\)".*/\1/p')"
    fi

    git_doctor_info "Detected PR #${pr_num} (${pr_state}) -> base '${pr_base}' | Mergeable: ${pr_mergeable} | Status: ${pr_merge_status}"

    if [[ "${pr_state}" != "OPEN" ]]; then
        git_doctor_success "PR #${pr_num} is already ${pr_state}."
        return 0
    fi

    # Check if PR has conflicts with base branch
    if [[ "${pr_mergeable}" == "CONFLICTING" || "${pr_merge_status}" == "DIRTY" ]]; then
        git_doctor_report_issue \
            "Pull Request #${pr_num} Has Merge Conflicts with Base Branch '${pr_base}'" \
            "PR #${pr_num} cannot be merged on GitHub because '${current_branch}' conflicts with '${pr_base}'." \
            "1) Fetch and merge base branch locally ('git fetch origin ${pr_base} && git merge origin/${pr_base}'), resolve conflicts, and push. 2) Rebase onto base branch ('git fetch origin ${pr_base} && git rebase origin/${pr_base}') and force-with-lease push." \
            "Fetch 'origin/${pr_base}', merge it into '${current_branch}', resolve conflicts locally, and push the resolution." \
            "Rebasing a shared PR branch requires '--force-with-lease', which rewrites commit hashes for other reviewers."

        if git_doctor_confirm "Fetch 'origin/${pr_base}' and start merging it into '${current_branch}' now?"; then
            git fetch origin "${pr_base}" && git merge "origin/${pr_base}" || git_doctor_resolve_conflicts_interactive
        fi
    fi

    # Check if repository has Auto-Merge disabled while scripts use `gh pr merge --auto`
    local auto_merge_allowed
    auto_merge_allowed="$(gh api repos/{owner}/{repo} --jq '.allow_auto_merge' 2>/dev/null || echo "unknown")"
    if [[ "${auto_merge_allowed}" == "false" ]]; then
        git_doctor_handle_automerge_disabled "${pr_num}"
    fi
}

# ------------------------------------------------------------------------------
# Dedicated Handler for GraphQL: Auto merge is not allowed (enablePullRequestAutoMerge)
# ------------------------------------------------------------------------------
git_doctor_handle_automerge_disabled() {
    local pr_num="${1:-}"

    git_doctor_report_issue \
        "GitHub Auto-Merge Disabled for Repository (GraphQL: enablePullRequestAutoMerge)" \
        "Your merge command or automation script passed the '--auto' flag (e.g. 'gh pr merge --auto'), which calls GitHub's GraphQL mutation 'enablePullRequestAutoMerge'. However, the 'Allow auto-merge' setting is disabled on this GitHub repository, causing GitHub to reject the request with: 'GraphQL: Auto merge is not allowed for this repository (enablePullRequestAutoMerge)'." \
        "1) Merge the PR directly without the '--auto' flag: 'gh pr merge ${pr_num} --merge' (or '--squash' / '--rebase').\n            2) Enable Auto-Merge on the repository so '--auto' works: 'gh repo edit --enable-auto-merge' (or in GitHub UI: Settings -> General -> Pull Requests -> Allow auto-merge).\n            3) Update your merge script to check if auto-merge is supported or fall back to direct 'gh pr merge' when '--auto' fails." \
        "If all checks have passed and the PR is ready now, merge directly without '--auto' ('gh pr merge ${pr_num} --merge'). If you rely on CI checks finishing before merge, enable auto-merge on the repo via 'gh repo edit --enable-auto-merge'." \
        "- Merging directly without '--auto' will fail if required status checks or branch protection reviews are still pending (or if you use '--admin', it will bypass branch protections entirely).\n            - Enabling auto-merge at the repository level requires Admin permissions on the GitHub repository and affects all contributors."

    git_doctor_choose "How would you like to resolve the PR #${pr_num:-<current>} Auto-Merge failure?" \
        "[Preferred - Immediate Merge] Merge PR directly now without '--auto' ('gh pr merge ${pr_num} --merge')" \
        "[Preferred - Squash Merge] Squash & merge PR directly now without '--auto' ('gh pr merge ${pr_num} --squash')" \
        "[Preferred - Repo Fix] Enable Auto-Merge on this GitHub repository ('gh repo edit --enable-auto-merge') and retry '--auto'" \
        "Skip / Do nothing now"
    local choice=$?
    case ${choice} in
        0)
            if command -v gh >/dev/null 2>&1; then
                git_doctor_info "Running: gh pr merge ${pr_num} --merge"
                if gh pr merge ${pr_num:+"${pr_num}"} --merge; then
                    git_doctor_success "PR merged successfully!"
                    ((GD_ISSUES_FIXED++)) || true
                fi
            else
                git_doctor_warn "Run manually: gh pr merge ${pr_num} --merge"
            fi
            ;;
        1)
            if command -v gh >/dev/null 2>&1; then
                git_doctor_info "Running: gh pr merge ${pr_num} --squash"
                if gh pr merge ${pr_num:+"${pr_num}"} --squash; then
                    git_doctor_success "PR squash-merged successfully!"
                    ((GD_ISSUES_FIXED++)) || true
                fi
            else
                git_doctor_warn "Run manually: gh pr merge ${pr_num} --squash"
            fi
            ;;
        2)
            if command -v gh >/dev/null 2>&1; then
                git_doctor_info "Enabling auto-merge on repository via 'gh repo edit --enable-auto-merge'..."
                if gh repo edit --enable-auto-merge; then
                    git_doctor_success "Repository auto-merge enabled! Retrying 'gh pr merge ${pr_num} --auto --merge'..."
                    gh pr merge ${pr_num:+"${pr_num}"} --auto --merge && ((GD_ISSUES_FIXED++)) || true
                else
                    git_doctor_error "Failed to enable auto-merge (check if you have Admin permissions on the repo)."
                fi
            else
                git_doctor_warn "Run manually: gh repo edit --enable-auto-merge"
            fi
            ;;
        3)
            git_doctor_info "Skipped PR merge action."
            ;;
    esac
}

# ------------------------------------------------------------------------------
# Log / Error Output Analyzer (Self-Analyzing Mode for Error Logs)
# ------------------------------------------------------------------------------
git_doctor_analyze_log() {
    local log_content="$1"

    git_doctor_section "Log / Error Output Self-Analysis"

    local matched=0

    # Pattern 1: fatal: ref refs/remotes/origin/HEAD is not a symbolic ref
    if echo "${log_content}" | grep -qE "refs/remotes/origin/HEAD is not a symbolic ref|Base branch detected:[[:space:]]*$"; then
        matched=1
        local guessed_base
        guessed_base="$(git_doctor_detect_base_branch origin 2>/dev/null || echo "main")"

        git_doctor_report_issue \
            "Missing Remote HEAD Reference ('fatal: ref refs/remotes/origin/HEAD is not a symbolic ref')" \
            "Your script tried to detect the default base branch using 'git symbolic-ref refs/remotes/origin/HEAD', which failed because 'origin/HEAD' is not set locally. As a result, 'Base branch detected:' resolved to an empty string." \
            "1) Run 'git remote set-head origin --auto' to automatically fetch and link the default branch from origin.\n            2) Or set it explicitly: 'git remote set-head origin ${guessed_base}'.\n            3) In scripts, add a fallback when symbolic-ref fails (e.g., check 'gh repo view --json defaultBranchRef' or fallback to 'main'/'master')." \
            "Run 'git remote set-head origin --auto' (or 'git remote set-head origin ${guessed_base}') so local Git knows the remote's default branch." \
            "If 'Base branch detected' is empty in an automated script, commands like 'git diff origin/\${BASE}' or 'gh pr create --base \"\${BASE}\"' can compare against the wrong ref or fail unpredictably."

        if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
            if git_doctor_confirm "Fix 'refs/remotes/origin/HEAD' in this repository now?"; then
                git remote set-head origin --auto 2>/dev/null || git remote set-head origin "${guessed_base}" 2>/dev/null && {
                    git_doctor_success "Fixed refs/remotes/origin/HEAD -> $(git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null)"
                    ((GD_ISSUES_FIXED++)) || true
                }
            fi
        fi
    fi

    # Pattern 2: GraphQL: Auto merge is not allowed for this repository (enablePullRequestAutoMerge)
    if echo "${log_content}" | grep -qE "enablePullRequestAutoMerge|Auto merge is not allowed for this repository"; then
        matched=1
        local pr_num
        pr_num="$(echo "${log_content}" | sed -n 's/.*Existing PR: #\([0-9][0-9]*\).*/\1/p' | head -n1)"
        git_doctor_handle_automerge_disabled "${pr_num}"
    fi

    # Pattern 3: Non-fast-forward / rejected push
    if echo "${log_content}" | grep -qE "non-fast-forward|failed to push some refs|Updates were rejected because the remote contains work"; then
        matched=1
        git_doctor_report_issue \
            "Push Rejected (Non-Fast-Forward / Remote Has New Commits)" \
            "The remote branch has commits that you do not have locally, so Git blocked the push to prevent losing remote history." \
            "1) 'git pull --rebase' then 'git push'.\n            2) 'git pull --no-rebase' (merge commit) then 'git push'.\n            3) 'git push --force-with-lease' (only if you intentionally rewrote history on your own feature branch)." \
            "Run 'git pull --rebase' to replay your local changes on top of the latest remote branch, resolve any conflicts, and then push." \
            "Using '--force' or '--force-with-lease' on a shared branch (like main/rc) will overwrite commits pushed by others."
    fi

    # Pattern 4: Merge conflict detected in log
    if echo "${log_content}" | grep -qE "CONFLICT \(content\)|Automatic merge failed; fix conflicts"; then
        matched=1
        git_doctor_report_issue \
            "Automatic Merge Failed Due to Conflicts" \
            "Git could not automatically combine changes because both branches modified the same lines in one or more files." \
            "1) Run 'git status' to list conflicted files, edit conflict markers, 'git add <file>', and 'git commit'.\n            2) Run 'git merge --abort' to undo the merge attempt." \
            "Use Git Doctor's interactive conflict resolver to inspect diffs and choose ours/theirs/manual edits per file." \
            "Committing files that still contain '<<<<<<<' markers will break your build or code syntax."
    fi

    # Pattern 5: Local changes would be overwritten by merge/checkout
    if echo "${log_content}" | grep -qE "local changes to the following files would be overwritten|Please commit your changes or stash them"; then
        matched=1
        git_doctor_report_issue \
            "Uncommitted Local Changes Blocking Checkout/Merge/Pull" \
            "You have modified files in your working directory that conflict with incoming changes from the target branch." \
            "1) Stash changes temporarily: 'git stash push -u', perform the merge/pull, then restore with 'git stash pop'.\n            2) Commit your changes first: 'git add -A && git commit'." \
            "Run 'git stash push -u' before pulling/merging, then 'git stash pop' afterwards." \
            "Running 'git reset --hard' or 'git checkout -f' will permanently destroy your uncommitted local modifications."
    fi

    # Pattern 6: GH Protected branch / Required status checks failed
    if echo "${log_content}" | grep -qE "Protected branch rules|Required status check|review is required"; then
        matched=1
        git_doctor_report_issue \
            "GitHub Branch Protection Blocking Merge" \
            "The target branch has branch protection rules requiring passing CI status checks or approving PR reviews before merging." \
            "1) Wait for CI checks to pass and request a review ('gh pr status').\n            2) Enable auto-merge on the repo and use 'gh pr merge --auto'.\n            3) Use 'gh pr merge --admin' ONLY in emergencies if you have admin rights." \
            "Check PR requirements with 'gh pr checks' and wait for required checks/reviews to complete." \
            "Bypassing protections with '--admin' can merge broken code into a protected release branch."
    fi

    # Pattern 7: SSH publickey / remote read failure
    if echo "${log_content}" | grep -qE "Permission denied \(publickey|Could not read from remote repository"; then
        matched=1
        git_doctor_report_issue \
            "SSH Authentication Failed ('Permission denied (publickey)')" \
            "Git tried to connect over SSH, but the remote server rejected your SSH key or no valid key was offered." \
            "1) Check 'ssh-add -l' and load your key ('ssh-add ~/.ssh/id_ed25519').\n            2) Run 'git-doctor.sh --connectivity' to test SSH vs HTTPS and switch protocols if HTTPS works." \
            "Run 'git-doctor.sh --connectivity' to test SSH vs HTTPS and verify your key or switch remote URL." \
            "Adding a new SSH key requires uploading the public key (.pub) to your Git host account."
    fi

    # Pattern 8: DNS / Network / Timeout failure
    if echo "${log_content}" | grep -qE "Could not resolve host|Failed to connect to .* port [0-9]+|Connection timed out|Connection refused"; then
        matched=1
        git_doctor_report_issue \
            "Remote Network / DNS / Port Connectivity Failure" \
            "Git could not reach the remote host (DNS failure, blocked port 22/443, or proxy/VPN issue)." \
            "1) Run 'git-doctor.sh --connectivity' to compare SSH (port 22/443) vs HTTPS (port 443) and inspect proxy settings.\n            2) Check VPN/proxy env vars (HTTP_PROXY/HTTPS_PROXY) and 'git config http.proxy'." \
            "Run 'git-doctor.sh --connectivity' to pinpoint whether DNS, firewall, or proxy is blocking the connection." \
            "Forcing proxy bypass or switching networks may be required on restricted corporate Wi-Fi."
    fi

    # Pattern 9: TLS / SSL Certificate verification failure
    if echo "${log_content}" | grep -qE "SSL certificate problem|unable to get local issuer certificate|certificate verify failed"; then
        matched=1
        git_doctor_report_issue \
            "HTTPS TLS / SSL Certificate Verification Failed" \
            "Git's HTTPS client could not verify the server's SSL certificate (often caused by a corporate proxy/MITM CA not in the trust store)." \
            "1) Point Git to your CA bundle: 'git config --global http.sslCAInfo /path/to/ca-bundle.crt'.\n            2) Or switch the remote to SSH via 'git-doctor.sh --connectivity'." \
            "Configure 'http.sslCAInfo' with your trusted CA certificate or switch to SSH." \
            "Never leave 'http.sslVerify false' enabled globally as it exposes credentials to MITM attacks."
    fi

    # Pattern 10: HTTPS Authentication / Token failure
    if echo "${log_content}" | grep -qE "Authentication failed for|Support for password authentication was removed|could not read Username"; then
        matched=1
        git_doctor_report_issue \
            "HTTPS Git Authentication Failed" \
            "Git over HTTPS failed to authenticate (missing/expired Personal Access Token or credential helper)." \
            "1) Run 'gh auth login' (for GitHub) or configure 'git config --global credential.helper'.\n            2) Or switch to SSH via 'git-doctor.sh --connectivity'." \
            "Authenticate with a Personal Access Token / 'gh auth login', or switch to SSH." \
            "Password authentication over HTTPS is disabled on GitHub and most modern Git hosts."
    fi

    if (( matched == 0 )); then
        git_doctor_info "No known failure signatures matched in the provided log. Running full live repository diagnostics..."
        git_doctor_run_all_checks
    fi
}

# ------------------------------------------------------------------------------
# Interactive Branch Comparison & Diff Explorer
# ------------------------------------------------------------------------------
git_doctor_compare_branches() {
    git_doctor_section "Branch Comparison & Diff Inspector"

    local current_branch base_branch
    current_branch="$(git symbolic-ref --quiet --short HEAD 2>/dev/null || echo "HEAD")"
    base_branch="${1:-$(git_doctor_detect_base_branch origin 2>/dev/null || echo "main")}"
    local target_branch="${2:-${current_branch}}"

    # Prefer origin/<base> if local base doesn't exist
    local base_ref="${base_branch}"
    if ! git rev-parse --verify --quiet "${base_ref}" >/dev/null 2>&1; then
        if git rev-parse --verify --quiet "origin/${base_branch}" >/dev/null 2>&1; then
            base_ref="origin/${base_branch}"
        fi
    fi

    if ! git rev-parse --verify --quiet "${base_ref}" >/dev/null 2>&1; then
        git_doctor_warn "Base reference '${base_branch}' not found locally. Prompting for branch selection:"
        git branch -a
        read -r -p "Enter base branch to compare against (e.g. origin/main, main): " base_ref
    fi

    echo -e "\n${GD_BOLD}Comparing Base [${GD_CYAN}${base_ref}${GD_RESET}${GD_BOLD}] <---> Target [${GD_GREEN}${target_branch}${GD_RESET}${GD_BOLD}]${GD_RESET}"
    echo -e "${GD_DIM}------------------------------------------------------------------------------${GD_RESET}"

    local counts behind ahead
    counts="$(git rev-list --left-right --count "${base_ref}...${target_branch}" 2>/dev/null || echo "0 0")"
    behind="$(echo "${counts}" | awk '{print $1}')"
    ahead="$(echo "${counts}" | awk '{print $2}')"

    echo -e "  • Commits in ${GD_GREEN}${target_branch}${GD_RESET} not in ${GD_CYAN}${base_ref}${GD_RESET} (Ahead):  ${GD_BOLD}${ahead}${GD_RESET}"
    echo -e "  • Commits in ${GD_CYAN}${base_ref}${GD_RESET} not in ${GD_GREEN}${target_branch}${GD_RESET} (Behind): ${GD_BOLD}${behind}${GD_RESET}"

    # Check if merging base_ref into target_branch would cause conflicts (dry-run merge-tree)
    if git merge-base "${base_ref}" "${target_branch}" >/dev/null 2>&1; then
        local merge_base
        merge_base="$(git merge-base "${base_ref}" "${target_branch}")"
        local merge_tree_out
        merge_tree_out="$(git merge-tree "${merge_base}" "${target_branch}" "${base_ref}" 2>/dev/null || true)"
        if echo "${merge_tree_out}" | grep -q "<<<<<<<"; then
            echo -e "  • Merge Simulation: ${GD_RED}${GD_BOLD}CONFLICTS DETECTED if merged now!${GD_RESET}"
        else
            echo -e "  • Merge Simulation: ${GD_GREEN}${GD_BOLD}Clean merge (no conflicts predicted)${GD_RESET}"
        fi
    fi

    while true; do
        git_doctor_choose "Branch Comparison & Diff Menu (${base_ref} vs ${target_branch}):" \
            "Show summary of changed files ('git diff --stat ${base_ref}...${target_branch}')" \
            "Show commit log difference ('git log --oneline --graph --left-right ${base_ref}...${target_branch}')" \
            "Show full code diff ('git diff ${base_ref}...${target_branch}')" \
            "Diff a specific file between '${base_ref}' and '${target_branch}'" \
            "Change compared branches" \
            "Return / Exit comparison"
        case $? in
            0)
                echo ""
                git --no-pager diff --stat "${base_ref}...${target_branch}"
                ;;
            1)
                echo ""
                git --no-pager log --oneline --graph --left-right --boundary "${base_ref}...${target_branch}"
                ;;
            2)
                echo ""
                git --no-pager diff "${base_ref}...${target_branch}"
                ;;
            3)
                git --no-pager diff --name-only "${base_ref}...${target_branch}"
                local diff_file
                read -r -p "Enter file path to diff: " diff_file
                if [[ -n "${diff_file}" ]]; then
                    git --no-pager diff "${base_ref}...${target_branch}" -- "${diff_file}"
                fi
                ;;
            4)
                git branch -a
                read -r -p "Enter new base branch [${base_ref}]: " input_base
                read -r -p "Enter new target branch [${target_branch}]: " input_target
                base_ref="${input_base:-${base_ref}}"
                target_branch="${input_target:-${target_branch}}"
                ;;
            5)
                break
                ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# Run All Diagnostic Checks
# ------------------------------------------------------------------------------
git_doctor_run_all_checks() {
    GD_ISSUES_FOUND=0
    GD_ISSUES_FIXED=0

    git_doctor_check_repo_and_locks || return 1
    git_doctor_check_remote_head
    git_doctor_check_connectivity
    git_doctor_check_state_and_conflicts
    git_doctor_check_working_tree
    git_doctor_check_upstream_and_divergence
    git_doctor_check_github_pr

    git_doctor_section "Diagnostic Summary"
    if (( GD_ISSUES_FOUND == 0 )); then
        git_doctor_success "🎉 Healthy repository! No Git issues detected."
    else
        echo -e "  • Total Issues Detected: ${GD_BOLD}${GD_YELLOW}${GD_ISSUES_FOUND}${GD_RESET}"
        echo -e "  • Total Issues Fixed:    ${GD_BOLD}${GD_GREEN}${GD_ISSUES_FIXED}${GD_RESET}"
        if (( GD_ISSUES_FOUND > GD_ISSUES_FIXED )); then
            git_doctor_warn "$((GD_ISSUES_FOUND - GD_ISSUES_FIXED)) issue(s) remain unresolved or skipped."
        else
            git_doctor_success "All detected issues have been resolved!"
        fi
    fi
}

# ------------------------------------------------------------------------------
# Interactive Main Menu
# ------------------------------------------------------------------------------
git_doctor_interactive_menu() {
    git_doctor_banner
    while true; do
        git_doctor_choose "What would you like Git Doctor to do?" \
            "Run Full Self-Analysis & Interactive Fix (Recommended)" \
            "Diagnose Remote Connectivity (SSH vs HTTPS / Proxy / TLS / Auth)" \
            "Paste / Analyze a Failed Git or PR Log Output" \
            "Compare Branches & Inspect Diffs" \
            "Resolve Merge Conflicts Interactively" \
            "Fix Missing 'origin/HEAD' Base Branch Detection" \
            "Fix GitHub PR Merge / Auto-Merge Error" \
            "Exit Git Doctor"
        case $? in
            0)
                git_doctor_run_all_checks
                ;;
            1)
                git_doctor_check_connectivity
                ;;
            2)
                echo -e "\n${GD_CYAN}Paste your Git/PR log below (press Ctrl+D on a new line or type 'EOF' on a new line when done):${GD_RESET}"
                local pasted_log="" line=""
                while IFS= read -r line; do
                    [[ "${line}" == "EOF" ]] && break
                    pasted_log+="${line}"$'\n'
                done
                git_doctor_analyze_log "${pasted_log}"
                ;;
            3)
                git_doctor_compare_branches
                ;;
            4)
                git_doctor_resolve_conflicts_interactive
                ;;
            5)
                git_doctor_check_remote_head
                ;;
            6)
                local pr_id
                read -r -p "Enter PR number (or press Enter to auto-detect from current branch): " pr_id
                git_doctor_handle_automerge_disabled "${pr_id}"
                ;;
            7)
                git_doctor_info "Goodbye! Happy coding."
                break
                ;;
        esac
    done
}

# ------------------------------------------------------------------------------
# CLI Usage / Help
# ------------------------------------------------------------------------------
git_doctor_usage() {
    cat <<EOF
Usage: $(basename "${BASH_SOURCE[0]}") [OPTIONS]

Self-analyzing, interactive Git diagnostic, diff, and repair utility.

Options:
  -c, --check                  Run full repository diagnostics and interactive fixer
  -n, --connectivity           Diagnose remote connectivity (SSH vs HTTPS, proxy, TLS, auth)
  -H, --hosts <h1,h2,...>      Comma/space-separated hosts or URLs to test (e.g. github.jaganathan.co.uk:2222)
      --host <target>          Add a single host or URL to test (repeatable)
  -i, --interactive            Launch interactive Git Doctor main menu (default if no args)
  -l, --analyze-log <file|->   Analyze a Git/PR error log file (or '-' for stdin) and suggest fixes
  -d, --compare [base] [head]  Compare branches, simulate merges, and inspect diffs interactively
  -r, --resolve-conflicts      Launch interactive merge conflict resolver
  -y, --yes                    Auto-apply preferred safe fixes without prompting
  -h, --help                   Show this help message and exit

Examples:
  ./scripts/lib/git/git-doctor.sh
  ./scripts/lib/git/git-doctor.sh --check
  ./scripts/lib/git/git-doctor.sh --compare main rc
  ./scripts/lib/git/git-doctor.sh --analyze-log merge_error.log
  cat merge_error.log | ./scripts/lib/git/git-doctor.sh --analyze-log -
EOF
}

# ------------------------------------------------------------------------------
# Main Entrypoint Function (Callable when sourced or executed directly)
# ------------------------------------------------------------------------------
git_doctor_run() {
    if [[ $# -eq 0 ]]; then
        # If stdin is piped, analyze stdin log automatically
        if [[ ! -t 0 ]]; then
            local stdin_log
            stdin_log="$(cat)"
            git_doctor_banner
            git_doctor_analyze_log "${stdin_log}"
            return 0
        fi
        git_doctor_interactive_menu
        return 0
    fi

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -c|--check)
                git_doctor_banner
                git_doctor_run_all_checks
                shift
                ;;
            -n|--connectivity|--network)
                shift
                # Consume any non-flag target args immediately following --connectivity
                while [[ $# -gt 0 && "$1" != -* ]]; do
                    git_doctor_add_conn_targets "$1"
                    shift
                done
                git_doctor_banner
                git_doctor_check_connectivity
                ;;
            -H|--hosts|--host)
                shift
                if [[ -z "${1:-}" ]]; then
                    git_doctor_error "Missing argument for --hosts/--host."
                    return 1
                fi
                git_doctor_add_conn_targets "$1"
                shift
                ;;
            -i|--interactive)
                git_doctor_interactive_menu
                shift
                ;;
            -l|--analyze-log)
                shift
                if [[ -z "${1:-}" ]]; then
                    git_doctor_error "Missing argument for --analyze-log (provide a file path, '-' for stdin, or raw log text)."
                    return 1
                fi
                git_doctor_banner
                if [[ "$1" == "-" ]]; then
                    git_doctor_analyze_log "$(cat)"
                elif [[ -f "$1" ]]; then
                    git_doctor_analyze_log "$(cat "$1")"
                else
                    git_doctor_analyze_log "$1"
                fi
                shift
                ;;
            -d|--compare|--diff)
                shift
                local base_arg="${1:-}"
                local target_arg="${2:-}"
                [[ -n "${base_arg}" ]] && shift
                [[ -n "${target_arg}" ]] && shift
                git_doctor_banner
                git_doctor_compare_branches "${base_arg}" "${target_arg}"
                ;;
            -r|--resolve-conflicts)
                git_doctor_banner
                git_doctor_resolve_conflicts_interactive
                shift
                ;;
            -y|--yes)
                GD_AUTO_MODE=true
                shift
                ;;
            -h|--help)
                git_doctor_usage
                return 0
                ;;
            *)
                git_doctor_error "Unknown option: $1"
                git_doctor_usage
                return 1
                ;;
        esac
    done
}

# Execute if run directly (not sourced)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    git_doctor_run "$@"
fi
