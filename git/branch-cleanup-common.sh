#!/usr/bin/env bash

# Shared Git plumbing, protected-branch, and worktree-safety helpers
# for git-clear-deleted-branches and git-delete-merged-branches.

BRANCH_CLEANUP_WORKTREES_PORCELAIN=""
BRANCH_CLEANUP_WT_STATE=""
BRANCH_CLEANUP_WT_REASON=""

branch_cleanup_require_repo() {
  if ! git rev-parse --git-dir >/dev/null 2>&1; then
    printf 'Error: not inside a git repository.\n' >&2
    exit 1
  fi
}

branch_cleanup_display_path() {
  local path="${1}"
  if [[ -n "${HOME:-}" && "${path}" == "${HOME}/"* ]]; then
    printf '%s/%s\n' '~' "${path#"${HOME}/"}"
  else
    printf '%s\n' "${path}"
  fi
}

branch_cleanup_default_branch() {
  local remote="${1:-origin}"
  local ref=""

  ref="$(git symbolic-ref --quiet --short "refs/remotes/${remote}/HEAD" 2>/dev/null || true)"
  if [[ -n "${ref}" ]]; then
    printf '%s\n' "${ref#"${remote}/"}"
    return 0
  fi

  if [[ "${remote}" != "origin" ]]; then
    ref="$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)"
    if [[ -n "${ref}" ]]; then
      printf '%s\n' "${ref#origin/}"
      return 0
    fi
  fi
}

branch_cleanup_is_protected() {
  local branch="${1}"
  local remote="${2:-origin}"
  local default_branch=""

  case "${branch}" in
    master|main|develop|dev)
      return 0
      ;;
  esac

  default_branch="$(branch_cleanup_default_branch "${remote}")"
  if [[ -n "${default_branch}" && "${branch}" == "${default_branch}" ]]; then
    return 0
  fi

  return 1
}

branch_cleanup_load_worktrees() {
  BRANCH_CLEANUP_WORKTREES_PORCELAIN="$(git worktree list --porcelain)"
}

branch_cleanup_inspect_worktree() {
  local wt_path="${1}"
  local meta="" state="" reason="" git_dir="" status_out=""

  BRANCH_CLEANUP_WT_STATE=""
  BRANCH_CLEANUP_WT_REASON=""

  meta="$(
    TARGET_PATH="${wt_path}" awk '
      function flush() {
        if (path == ENVIRON["TARGET_PATH"]) {
          if (idx == 1) {
            print "main"
          } else if (prunable) {
            print "prunable"
            if (prunable_reason != "") print prunable_reason
          } else if (locked) {
            print "locked"
            if (locked_reason != "") print locked_reason
          } else {
            print "linked"
          }
          found = 1
          exit 0
        }
      }
      /^worktree / {
        if (path != "") flush()
        idx++
        path = substr($0, 10)
        locked = 0
        locked_reason = ""
        prunable = 0
        prunable_reason = ""
      }
      /^locked$/ { locked = 1; locked_reason = "" }
      /^locked / { locked = 1; locked_reason = substr($0, 8) }
      /^prunable$/ { prunable = 1; prunable_reason = "" }
      /^prunable / { prunable = 1; prunable_reason = substr($0, 10) }
      END {
        if (!found && path != "") flush()
      }
    ' <<< "${BRANCH_CLEANUP_WORKTREES_PORCELAIN}"
  )"

  state="${meta%%$'\n'*}"
  if [[ "${meta}" == *$'\n'* ]]; then
    reason="${meta#*$'\n'}"
  fi

  if [[ "${state}" == "main" ]]; then
    BRANCH_CLEANUP_WT_STATE="main"
    return 0
  fi

  if [[ "${state}" == "prunable" || ! -d "${wt_path}" ]]; then
    BRANCH_CLEANUP_WT_STATE="prunable"
    BRANCH_CLEANUP_WT_REASON="${reason}"
    return 0
  fi

  if [[ "${state}" == "locked" ]]; then
    BRANCH_CLEANUP_WT_STATE="locked"
    BRANCH_CLEANUP_WT_REASON="${reason}"
    return 0
  fi

  git_dir="$(git -C "${wt_path}" rev-parse --git-dir 2>/dev/null || true)"
  if [[ -n "${git_dir}" ]]; then
    if [[ "${git_dir}" != /* ]]; then
      git_dir="${wt_path}/${git_dir}"
    fi
    if [[ -d "${git_dir}/rebase-merge" || -d "${git_dir}/rebase-apply" || \
          -f "${git_dir}/MERGE_HEAD" || -f "${git_dir}/CHERRY_PICK_HEAD" || \
          -f "${git_dir}/REVERT_HEAD" || -f "${git_dir}/BISECT_LOG" ]]; then
      BRANCH_CLEANUP_WT_STATE="in_progress"
      return 0
    fi
  fi

  if ! status_out="$(git -C "${wt_path}" status --porcelain --untracked-files=normal 2>/dev/null)"; then
    BRANCH_CLEANUP_WT_STATE="dirty"
    return 0
  fi

  if [[ -n "${status_out}" ]]; then
    BRANCH_CLEANUP_WT_STATE="dirty"
    return 0
  fi

  BRANCH_CLEANUP_WT_STATE="clean"
  return 0
}

branch_cleanup_has_unpushed_upstream() {
  local branch="${1}"
  local upstream_ref=""

  upstream_ref="$(git for-each-ref --format='%(upstream)' "refs/heads/${branch}" 2>/dev/null || true)"
  if [[ -z "${upstream_ref}" ]] || ! git rev-parse --verify --quiet "${upstream_ref}^{commit}" >/dev/null 2>&1; then
    return 1
  fi

  if ! git merge-base --is-ancestor "refs/heads/${branch}" "${upstream_ref}" 2>/dev/null; then
    return 0
  fi

  return 1
}

branch_cleanup_compare_ref() {
  local remote="${1:-origin}"
  local explicit_base="${2:-}"
  local ref="" candidate=""

  if [[ -n "${explicit_base}" ]]; then
    printf '%s\n' "${explicit_base}"
    return 0
  fi

  ref="$(git symbolic-ref --quiet --short "refs/remotes/${remote}/HEAD" 2>/dev/null || true)"
  if [[ -n "${ref}" ]] && git rev-parse --verify --quiet "${ref}^{commit}" >/dev/null 2>&1; then
    printf '%s\n' "${ref}"
    return 0
  fi

  for candidate in "${remote}/master" "${remote}/main" "origin/master" "origin/main" "master" "main"; do
    if git rev-parse --verify --quiet "${candidate}^{commit}" >/dev/null 2>&1; then
      printf '%s\n' "${candidate}"
      return 0
    fi
  done
}

branch_cleanup_print_worktree_summary() {
  local branch="${1}"
  local display_path="${2}"
  local compare_ref="${3:-}"
  local ref_line="" upstream_short="" upstream_track="" desc="" tip=""
  local ahead_count="" noun=""
  local c_reset="" c_bold="" c_dim="" c_cyan="" c_green="" c_yellow=""

  if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    c_reset=$'\033[0m'
    c_bold=$'\033[1m'
    c_dim=$'\033[2m'
    c_cyan=$'\033[1;36m'
    c_green=$'\033[32m'
    c_yellow=$'\033[33m'
  fi

  ref_line="$(
    LC_ALL=C git for-each-ref \
      --format='%(upstream:short)%1f%(upstream:track,nobracket)' \
      "refs/heads/${branch}"
  )"
  IFS=$'\x1f' read -r upstream_short upstream_track <<< "${ref_line}"

  desc="$(git config --get "branch.${branch}.description" 2>/dev/null || true)"
  desc="${desc%%$'\n'*}"

  tip="$(git log -1 --format='%h %s (%cr)' "refs/heads/${branch}" 2>/dev/null || true)"

  printf "Branch '%s%s%s' in worktree %s%s%s\n" \
    "${c_cyan}" "${branch}" "${c_reset}" \
    "${c_bold}" "${display_path}" "${c_reset}"

  if [[ -n "${desc}" ]]; then
    printf "  %sDesc     :%s %s\n" "${c_dim}" "${c_reset}" "${desc}"
  fi

  printf "  %sWorktree :%s %sclean, unlocked%s\n" \
    "${c_dim}" "${c_reset}" "${c_green}" "${c_reset}"

  if [[ -n "${upstream_short}" ]]; then
    if [[ "${upstream_track}" == "gone" ]]; then
      printf "  %sUpstream :%s %s %s(gone)%s\n" \
        "${c_dim}" "${c_reset}" "${upstream_short}" "${c_yellow}" "${c_reset}"
    elif [[ -n "${upstream_track}" ]]; then
      printf "  %sUpstream :%s %s (%s)\n" \
        "${c_dim}" "${c_reset}" "${upstream_short}" "${upstream_track}"
    else
      printf "  %sUpstream :%s %s\n" \
        "${c_dim}" "${c_reset}" "${upstream_short}"
    fi
  fi

  if [[ -n "${compare_ref}" ]] && git rev-parse --verify --quiet "${compare_ref}^{commit}" >/dev/null 2>&1; then
    if git merge-base --is-ancestor "refs/heads/${branch}" "${compare_ref}" 2>/dev/null; then
      printf "  %sMerge    :%s %smerged into %s%s\n" \
        "${c_dim}" "${c_reset}" "${c_green}" "${compare_ref}" "${c_reset}"
    else
      ahead_count="$(git rev-list --count "${compare_ref}..refs/heads/${branch}" 2>/dev/null || printf '0')"
      if [[ "${ahead_count}" == "1" ]]; then
        noun="commit"
      else
        noun="commits"
      fi
      printf "  %sMerge    :%s %snot an ancestor of %s (%s %s ahead; may be squash-merged)%s\n" \
        "${c_dim}" "${c_reset}" "${c_yellow}" "${compare_ref}" "${ahead_count}" "${noun}" "${c_reset}"
    fi
  fi

  if [[ -n "${tip}" ]]; then
    printf "  %sTip      :%s %s\n" "${c_dim}" "${c_reset}" "${tip}"
  fi
}

branch_cleanup_delete_branch() {
  local branch="${1}"
  local delete_flag="${2}"
  local wt_path="${3}"
  local dry_run="${4}"
  local check_upstream="${5:-false}"
  local compare_ref="${6:-}"
  local display_path="" answer=""

  if [[ "${check_upstream}" == "true" ]] && branch_cleanup_has_unpushed_upstream "${branch}"; then
    printf "Skipping '%s': not yet merged to its upstream (push or delete manually with 'git branch -D')\n" "${branch}" >&2
    return 0
  fi

  if [[ -z "${wt_path}" ]]; then
    if [[ "${dry_run}" == "true" ]]; then
      printf '[dry-run] git branch %s -- %s\n' "${delete_flag}" "${branch}"
      return 0
    fi
    git branch "${delete_flag}" -- "${branch}"
    return $?
  fi

  display_path="$(branch_cleanup_display_path "${wt_path}")"
  branch_cleanup_inspect_worktree "${wt_path}"

  case "${BRANCH_CLEANUP_WT_STATE}" in
    main)
      printf "Skipping '%s': checked out in main worktree (%s)\n" "${branch}" "${display_path}" >&2
      return 0
      ;;
    prunable)
      printf "Skipping '%s': worktree missing/prunable (%s); run 'git worktree prune'\n" "${branch}" "${display_path}" >&2
      return 0
      ;;
    locked)
      if [[ -n "${BRANCH_CLEANUP_WT_REASON}" ]]; then
        printf "Skipping '%s': worktree is locked (%s: %s)\n" "${branch}" "${display_path}" "${BRANCH_CLEANUP_WT_REASON}" >&2
      else
        printf "Skipping '%s': worktree is locked (%s)\n" "${branch}" "${display_path}" >&2
      fi
      return 0
      ;;
    in_progress)
      printf "Skipping '%s': worktree has an in-progress git operation (%s)\n" "${branch}" "${display_path}" >&2
      return 0
      ;;
    dirty)
      printf "Skipping '%s': worktree has uncommitted changes (%s)\n" "${branch}" "${display_path}" >&2
      return 0
      ;;
    clean)
      branch_cleanup_print_worktree_summary "${branch}" "${display_path}" "${compare_ref}"

      if [[ "${dry_run}" == "true" ]]; then
        printf "[dry-run] Would prompt to remove worktree (%s) and run: git branch %s -- %s\n" "${display_path}" "${delete_flag}" "${branch}"
        return 0
      fi

      if ! read -r -p "Remove worktree and delete branch '${branch}'? [y/N] " answer; then
        answer=""
      fi

      case "${answer}" in
        [yY]|[yY][eE][sS])
          if ! git worktree remove -- "${wt_path}"; then
            printf "Failed to remove worktree (%s); keeping branch '%s'\n" "${display_path}" "${branch}" >&2
            return 1
          fi
          printf 'Removed worktree %s\n' "${display_path}"
          git branch "${delete_flag}" -- "${branch}"
          return $?
          ;;
        *)
          printf "Skipping '%s' (kept worktree %s)\n" "${branch}" "${display_path}"
          return 0
          ;;
      esac
      ;;
    *)
      printf "Skipping '%s': unable to inspect worktree (%s)\n" "${branch}" "${display_path}" >&2
      return 1
      ;;
  esac
}
