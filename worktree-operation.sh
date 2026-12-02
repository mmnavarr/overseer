#!/bin/bash
# Run inside an operation terminal: wt and its hooks inherit this PTY.
set -u

if [ "$#" -ne 6 ]; then
    printf 'Usage: worktree-operation.sh MODE WT REPOSITORY TARGET OPTION RECEIPT\n' >&2
    exit 64
fi

mode=$1
wt=$2
repo=$3
target=$4
option=$5
receipt=$6
case "$mode" in
    create|switch|pull-request) label='Worktree creation' ;;
    remove|force-remove|remove-with-branch|force-remove-with-branch) label='Worktree removal' ;;
    *) printf 'Unknown operation: %s\n' "$mode" >&2; exit 64 ;;
esac
recorded=0
receipt_tmp=''

record_status() {
    local status=$1
    if [ "$recorded" -eq 1 ]; then
        return
    fi
    if [ -z "$receipt_tmp" ]; then
        receipt_tmp=$(/usr/bin/mktemp "${receipt}.tmp.XXXXXX") || {
            printf 'Cannot create completion receipt at %s (command exit %s).\n' "$receipt" "$status" >&2
            return 1
        }
    fi
    if printf '%s\n' "$status" > "$receipt_tmp" && /bin/mv -f "$receipt_tmp" "$receipt"; then
        recorded=1
        receipt_tmp=''
    else
        printf 'Cannot publish completion receipt at %s (command exit %s).\n' "$receipt" "$status" >&2
        return 1
    fi
}

on_exit() {
    local status=$?
    trap - EXIT
    if [ "$recorded" -eq 0 ]; then
        record_status "$status"
        printf '\n%s command completed; review output above\n' "$label"
        printf 'Command exit status: %s\n' "$status"
    fi
    if [ -n "$receipt_tmp" ]; then
        /bin/rm -f "$receipt_tmp"
    fi
    # Only after the receipt: Overseer treats a missing PID file plus a missing
    # receipt as a helper that never started.
    /bin/rm -f "${receipt}.pid"
    exit "$status"
}

trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# Check receipt writability before creating anything. mktemp uses mode 0600.
receipt_tmp=$(/usr/bin/mktemp "${receipt}.tmp.XXXXXX") || exit 73
# Overseer checks this PID before treating a vanished terminal as a failure.
printf '%s\n' "$$" > "${receipt}.pid" || exit 73

remove_worktree() {
    # Recheck identity (and, unless forced, cleanliness) immediately before
    # handing off to wt. Use an absolute path, not a branch shortcut that could
    # target another tree. force-remove runs only after you confirmed the
    # worktree's uncommitted changes in Overseer. Without --no-delete-branch,
    # wt deletes the branch only when it's merged; unmerged branches stay.
    local force=$1 keep_branch=$2 root common target_common git_dir branch changes
    local args=(--foreground)
    if [ "$keep_branch" = yes ]; then
        args+=(--no-delete-branch)
    fi
    root=$(git -C "$target" rev-parse --show-toplevel) || return 1
    common=$(git -C "$repo" rev-parse --path-format=absolute --git-common-dir) || return 1
    target_common=$(git -C "$target" rev-parse --path-format=absolute --git-common-dir) || return 1
    git_dir=$(git -C "$target" rev-parse --path-format=absolute --git-dir) || return 1
    if [ "$root" != "$target" ] || [ "$target_common" != "$common" ] || [ "$git_dir" = "$common" ]; then
        printf 'Refusing removal: target is not a linked worktree of this project.\n' >&2
        return 1
    fi
    branch=$(git -C "$target" symbolic-ref --quiet --short HEAD)
    if [ "$?" -gt 1 ] || [ "$branch" != "$option" ]; then
        printf 'Refusing removal: the worktree branch changed after confirmation.\n' >&2
        return 1
    fi
    if [ "$force" = no ]; then
        changes=$(git -C "$target" status --porcelain=v1 --untracked-files=normal) || return 1
        if [ -n "$changes" ]; then
            printf 'Refusing removal: worktree has uncommitted or untracked files.\n' >&2
            return 1
        fi
    else
        args+=(--force)
    fi
    "$wt" -C "$repo" remove "${args[@]}" -- "$target"
    local status=$?
    if [ "$status" -eq 0 ] && [ -e "$target" ]; then
        printf 'Removal returned success but the worktree path still exists.\n' >&2
        return 1
    fi
    return "$status"
}

# An existing branch. A remote one (OPTION, e.g. origin/x) first gets a local
# branch of that name tracking it; then wt opens the branch as it is.
switch_branch() {
    case "$target" in
        -*) printf 'Refusing a branch name that starts with a dash.\n' >&2; return 64 ;;
    esac
    if [ -n "$option" ] && ! git -C "$repo" show-ref --verify --quiet "refs/heads/$target"; then
        git -C "$repo" branch --track "$target" "refs/remotes/$option" || return 1
    fi
    "$wt" -C "$repo" switch --no-cd "$target"
}

# A pull request by number: wt fetches its branch (a fork's too) and opens it.
switch_pull_request() {
    case "$target" in
        '' | *[!0-9]*) printf 'Not a pull request number: %s\n' "$target" >&2; return 64 ;;
    esac
    "$wt" -C "$repo" switch --no-cd "pr:$target"
}

# No pipeline, substitution, redirection, backgrounding, --yes or --no-hooks:
# project/user hooks see the original terminal and retain approval prompts.
case "$mode" in
    create) "$wt" -C "$repo" switch --create --base "$option" --no-cd "$target" ;;
    switch) switch_branch ;;
    pull-request) switch_pull_request ;;
    remove) remove_worktree no yes ;;
    force-remove) remove_worktree yes yes ;;
    remove-with-branch) remove_worktree no no ;;
    force-remove-with-branch) remove_worktree yes no ;;
esac
status=$?
record_status "$status"
printf '\n%s command completed; review output above\n' "$label"
printf 'Command exit status: %s\n' "$status"

# The controller can consume the receipt now; leave hook output on screen.
if [ -t 0 ]; then
    printf '\nPress Enter when you have finished reviewing this output. '
    IFS= read -r _ || :
fi
exit "$status"
