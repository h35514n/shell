#!/usr/bin/env bash

# Shared description and display helpers for fzf branch pickers.

branch_picker_local_name() {
  if [[ ${1} =~ ^remotes/[^/]+/(.+)$ ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
  else
    printf '%s\n' "${1}"
  fi
}

branch_picker_base() {
  git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null && return
  if git show-ref --verify --quiet refs/heads/master; then
    printf 'master\n'
  elif git show-ref --verify --quiet refs/heads/main; then
    printf 'main\n'
  fi
}

branch_picker_load_descriptions() {
  local key value
  declare -gA BRANCH_PICKER_DESCRIPTIONS=()

  while IFS= read -r -d '' key; do
    value="${key#*$'\n'}"
    key="${key%%$'\n'*}"
    key="${key#branch.}"
    BRANCH_PICKER_DESCRIPTIONS["${key%.description}"]="${value%%$'\n'*}"
  done < <(git config -z --get-regexp '^branch\..*\.description$')
  BRANCH_PICKER_DESCRIPTIONS_READY=1
}

branch_picker_description() {
  local ref="$1" base="$2" name desc ticket

  name="$(branch_picker_local_name "${ref}")"
  if [[ ${BRANCH_PICKER_DESCRIPTIONS_READY:-} == 1 ]]; then
    desc="${BRANCH_PICKER_DESCRIPTIONS["${name}"]-}"
  else
    desc="$(git config --get "branch.${name}.description" 2>/dev/null)" || desc=""
    desc="${desc%%$'\n'*}"
  fi
  if [[ -z ${desc} && -n ${base} ]]; then
    desc="$(git log --format=%s "${base}..${ref}" -- 2>/dev/null | tail -n 1)"
  fi

  if [[ ${name} =~ ^([A-Za-z]+-[0-9]+) ]]; then
    ticket="${BASH_REMATCH[1]}"
    shopt -s nocasematch
    if [[ ${desc} =~ ^\[?${ticket}\]?:?[[:space:]]+(.*)$ ]]; then
      desc="${BASH_REMATCH[1]}"
    fi
    shopt -u nocasematch
  fi

  # Keep the tab-delimited fzf fields and ANSI display stable.
  printf '%s' "${desc}" |
    LC_ALL=C tr '\t\r' '  ' |
    LC_ALL=C tr -d '\000-\010\013\014\016-\037\177'
}

# Emit key, decorated list label, optional preview title, and plain description.
branch_picker_row() {
  local key="$1" label="$2" desc="$3"
  printf '%s\t%s' "${key}" "${label}"
  if [[ -n ${desc} ]]; then
    printf '  \e[2m%s\e[0m' "${desc}"
  fi
  if (( $# >= 4 )); then
    printf '\t%s' "$4"
  fi
  printf '\t%s\n' "${desc}"
}

branch_picker_header() {
  local title="$1" desc="$2"
  if [[ -n ${desc} ]]; then
    printf '\e[1;36m%s\e[0m  \e[2m│\e[0m  %s\n\n' "${title}" "${desc}"
  else
    printf '\e[1;36m%s\e[0m\n\n' "${title}"
  fi
}

branch_picker_preview() {
  local mode="$1" ref="$2" desc="$3"
  branch_picker_header "${ref}" "${desc}"
  case "${mode}" in
    log) git log --format=extended --color=always "${ref}" ;;
    diff) git diff --color=always HEAD "${ref}" ;;
    stat) git diff --stat --color=always HEAD "${ref}" ;;
  esac
}
