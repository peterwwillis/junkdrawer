#!/usr/bin/env bash
#
# merge-my-prs.sh - pick some of your open PRs from a dialog menu, then merge
# them one at a time. Before each merge the PR branch is brought up to date
# with its base (the GitHub "Update branch" button, via `gh pr update-branch`)
# and its checks are awaited, because every merge makes the remaining PRs
# stale.
#
# Usage: bin/merge-my-prs.sh [options]
#   -a AUTHOR   list PRs authored by this GitHub user (default: @me, unless -A given)
#   -A ASSIGNEE list PRs assigned to this GitHub user (@me allowed); combine with
#               -a to require both
#   -m METHOD   squash | merge | rebase   (default: squash, this repo's norm)
#   -G          global: list PRs across ALL repos (found via gh search prs),
#               not just the repo of the current directory
#   -r          update branches by rebase instead of merge commit
#   -d          delete the head branch after each merge
#   -D          also list draft PRs (hidden by default; they can't be merged)
#   -S          also list stacked PRs whose base isn't their repo's default
#               branch (hidden by default; their parent must merge first)
#   -n          dry run: choose PRs and show the plan, change nothing
#   -h          help
#
# Needs: gh (authenticated), jq, dialog, and a real terminal (TTY).
# Never uses --admin: branch protection / required checks are respected.

set -euo pipefail

AUTHOR=""
ASSIGNEE=""
METHOD="squash"
GLOBAL=0
UPDATE_REBASE=0
DELETE_BRANCH=0
DRY_RUN=0
INCLUDE_DRAFTS=0
INCLUDE_STACKED=0

usage() { sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'; }

while getopts "a:A:m:GrdnDSh" opt; do
  case "$opt" in
    a) AUTHOR="$OPTARG" ;;
    A) ASSIGNEE="$OPTARG" ;;
    m) METHOD="$OPTARG" ;;
    G) GLOBAL=1 ;;
    r) UPDATE_REBASE=1 ;;
    d) DELETE_BRANCH=1 ;;
    n) DRY_RUN=1 ;;
    D) INCLUDE_DRAFTS=1 ;;
    S) INCLUDE_STACKED=1 ;;
    h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done

case "$METHOD" in squash | merge | rebase) ;; *)
  echo "invalid -m '$METHOD' (squash|merge|rebase)" >&2; exit 2 ;;
esac
[[ -z "$AUTHOR" && -z "$ASSIGNEE" ]] && AUTHOR="@me"
# Passed to gh as single argv elements, but still restrict them to valid logins.
for v in AUTHOR ASSIGNEE; do
  [[ -z "${!v}" || "${!v}" =~ ^(@me|[A-Za-z0-9][A-Za-z0-9-]{0,38})$ ]] || {
    echo "invalid $v '${!v}'" >&2; exit 2; }
done

for cmd in gh jq dialog; do
  command -v "$cmd" >/dev/null || { echo "missing dependency: $cmd" >&2; exit 1; }
done
[[ -t 0 && -t 1 ]] || { echo "needs an interactive terminal (dialog)" >&2; exit 1; }

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# ---------------------------------------------------------------- list PRs
# Every PR record gets a .repo field (nameWithOwner); the menu tags, per-repo
# default branches and every merge-loop gh call are repo-scoped from it.

detail_args=(--state open --limit 100
  --json "number,title,headRefName,baseRefName,isDraft,author")
[[ -n "$AUTHOR" ]] && detail_args+=(--author "$AUTHOR")
[[ -n "$ASSIGNEE" ]] && detail_args+=(--assignee "$ASSIGNEE")

if [[ "$GLOBAL" -eq 1 ]]; then
  # 1) find repos with matching open PRs via search, 2) fetch full PR details
  # per repo (search results lack headRefName/baseRefName).
  search_args=(search prs --state open --limit 200 --json "repository,isDraft")
  [[ -n "$AUTHOR" ]] && search_args+=(--author "$AUTHOR")
  [[ -n "$ASSIGNEE" ]] && search_args+=(--assignee "$ASSIGNEE")
  if ! gh "${search_args[@]}" 2>"$TMP/search.err" \
      | jq -r '[.[].repository.nameWithOwner] | unique[]' >"$TMP/repos.txt"; then
    echo "gh search prs failed: $(<"$TMP/search.err")" >&2
    exit 1
  fi
  n=0
  for repo in $(<"$TMP/repos.txt"); do
    if ! gh pr list -R "$repo" "${detail_args[@]}" >"$TMP/d$n.json" 2>/dev/null; then
      echo "warning: could not list PRs in $repo (deleted/archived?)" >&2
      continue
    fi
    jq --arg repo "$repo" 'map(.repo = $repo)' "$TMP/d$n.json" >"$TMP/d$n.r.json"
    n=$((n + 1))
  done
  if [[ "$n" -eq 0 ]]; then
    echo "No open PRs found across GitHub for author=${AUTHOR:--} assignee=${ASSIGNEE:--} (searched with 'gh search prs')."
    exit 0
  fi
  jq -s 'add' "$TMP"/d*.r.json >"$TMP/all.json"
else
  repo="$(gh repo view --json nameWithOwner -q .nameWithOwner)"
  gh pr list "${detail_args[@]}" >"$TMP/d0.json"
  jq --arg repo "$repo" 'map(.repo = $repo)' "$TMP/d0.json" >"$TMP/all.json"
fi

# Default branch of each repo involved; PRs of repos we can't read are hidden.
declare -A DEFAULT_BRANCH=()
mapfile -t all_repos < <(jq -r '[.[].repo] | unique[]' "$TMP/all.json")
: >"$TMP/defaults.tsv"
for repo in "${all_repos[@]}"; do
  if db="$(gh repo view "$repo" --json defaultBranchRef -q .defaultBranchRef.name 2>/dev/null)"; then
    printf '%s\t%s\n' "$repo" "$db" >>"$TMP/defaults.tsv"
    DEFAULT_BRANCH[$repo]="$db"
  else
    echo "warning: could not read the default branch of $repo; its PRs are hidden" >&2
  fi
done
defs_json="$(jq -Rn 'reduce (inputs | split("\t")) as [$r, $b] ({}; .[$r] = $b)' "$TMP/defaults.tsv")"

# Hide un-mergeable PRs unless -D (drafts) / -S (stacked) was given.
hidden_drafts="$(jq '[.[] | select(.isDraft)] | length' "$TMP/all.json")"
hidden_stacked="$(jq --argjson defs "$defs_json" \
  '[.[] | select(.baseRefName != $defs[.repo])] | length' "$TMP/all.json")"
jq --argjson defs "$defs_json" \
   --argjson d "$INCLUDE_DRAFTS" --argjson s "$INCLUDE_STACKED" \
  '[.[] | select(($d == 1 or (.isDraft | not))
                 and ($s == 1 or .baseRefName == $defs[.repo]))]' \
  "$TMP/all.json" >"$TMP/prs.json"

[[ "$INCLUDE_DRAFTS" -eq 1 ]] && hidden_drafts=0
[[ "$INCLUDE_STACKED" -eq 1 ]] && hidden_stacked=0
if [[ "$hidden_drafts" -gt 0 || "$hidden_stacked" -gt 0 ]]; then
  echo "Hidden: $hidden_drafts draft (-D to show), $hidden_stacked stacked on a non-default branch (-S to show); a PR can be both."
fi

count="$(jq length "$TMP/prs.json")"
if [[ "$count" -eq 0 ]]; then
  if [[ "$GLOBAL" -eq 1 ]]; then
    echo "No mergeable open PRs across GitHub for author=${AUTHOR:--} assignee=${ASSIGNEE:--}."
  else
    any="$(gh pr list --state open --limit 1 --json number 2>/dev/null | jq length)"
    if [[ "$any" -gt 0 ]]; then
      echo "No mergeable open PRs by author=${AUTHOR:--} assignee=${ASSIGNEE:--} in $repo (the repo does have open PRs by others)."
    else
      echo "No open PRs at all in $repo. Your PRs may live in other repos — run with -G to search all of them."
    fi
  fi
  exit 0
fi

# --------------------------------------------------------------- the menu
# dialog tag = "repo#number"; item = title + markers. Drafts and stacked PRs
# (base != repo default branch) start unchecked.
items=()
while IFS=$'\t' read -r r num title base draft; do
  marker=""
  [[ "$draft" == "true" ]] && marker=" [draft]"
  [[ "$base" != "${DEFAULT_BRANCH[$r]}" ]] && marker="$marker [base: $base]"
  state="on"
  [[ -n "$marker" ]] && state="off"
  items+=("$r#$num" "${title}${marker}" "$state")
done < <(jq -r 'sort_by(.repo, .number)[] |
  [.repo, .number, .title, .baseRefName, .isDraft] | @tsv' "$TMP/prs.json")

dialog --clear --separate-output \
  --title "Merge PRs" \
  --checklist "SPACE toggles, ENTER confirms. PRs merge grouped by repo, in ascending number order, one at a time." \
  0 0 0 "${items[@]}" 2>"$TMP/selected" || { clear; echo "Cancelled."; exit 0; }
clear

sel_repo=(); sel_num=()
while IFS= read -r e; do
  if [[ "$e" =~ ^[^#]+#[0-9]+$ ]]; then
    sel_repo+=("${e%%#*}")
    sel_num+=("${e##*#}")
  fi
done < <(sort -t'#' -k1,1 -k2,2n "$TMP/selected")

if [[ ${#sel_num[@]} -eq 0 ]]; then
  echo "Nothing selected."; exit 0
fi

echo "Will merge (in order), method=$METHOD:"
for i in "${!sel_num[@]}"; do
  jq -r --arg repo "${sel_repo[$i]}" --argjson n "${sel_num[$i]}" \
    '.[] | select(.repo==$repo and .number==$n) | "  [\(.repo)] #\(.number) \(.title)"' "$TMP/prs.json"
done
if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "(dry run - nothing changed)"; exit 0
fi
read -r -p "Proceed? Merging is not easily reversible. [y/N] " ans
[[ "$ans" =~ ^[Yy]$ ]] || { echo "Aborted."; exit 0; }

# ---------------------------------------------------------------- helpers
pr_field() { gh pr view -R "$1" "$2" --json "$3" -q ".$3"; }

# mergeStateStatus is computed lazily and reads UNKNOWN for a moment.
merge_state() { # $1=repo $2=pr
  local repo="$1" n="$2" s i
  for i in $(seq 1 15); do
    s="$(pr_field "$repo" "$n" mergeStateStatus)"
    [[ "$s" != "UNKNOWN" ]] && { echo "$s"; return; }
    sleep 2
  done
  echo "UNKNOWN"
}

wait_for_new_head() { # $1=repo $2=pr $3=old sha
  local i
  for i in $(seq 1 30); do
    [[ "$(pr_field "$1" "$2" headRefOid)" != "$3" ]] && return 0
    sleep 2
  done
  return 1
}

wait_for_checks() { # $1=repo $2=pr; returns 0 pass, 1 fail/none
  local repo="$1" n="$2" rc
  sleep 5 # give GitHub time to register the new check runs
  for _ in 1 2 3 4 5 6; do
    rc=0
    # pipefail makes rc gh's exit code (0 pass, 1 fail, 8 pending)
    gh pr checks "$n" -R "$repo" --watch --interval 15 2>&1 | tee "$TMP/checks.out" || rc=$?
    [[ "$rc" -eq 0 ]] && return 0
    if grep -qi "no checks reported" "$TMP/checks.out"; then
      sleep 10; continue
    fi
    return 1
  done
  return 1
}

ask() { # $1 prompt -> 0 yes
  local a; read -r -p "$1 [y/N] " a; [[ "$a" =~ ^[Yy]$ ]]
}

# ------------------------------------------------------------- merge loop
merged=(); skipped=()

for i in "${!sel_num[@]}"; do
  repo="${sel_repo[$i]}"
  n="${sel_num[$i]}"
  dbranch="${DEFAULT_BRANCH[$repo]}"
  echo
  echo "=== [$repo] #$n: $(pr_field "$repo" "$n" title) ==="

  if [[ "$(pr_field "$repo" "$n" state)" != "OPEN" ]]; then
    echo "not open anymore; skipping"; skipped+=("[$repo] #$n (not open)"); continue
  fi
  if [[ "$(pr_field "$repo" "$n" isDraft)" == "true" ]]; then
    echo "draft; skipping (gh pr ready -R $repo $n first)"; skipped+=("[$repo] #$n (draft)"); continue
  fi
  base="$(pr_field "$repo" "$n" baseRefName)"
  if [[ "$base" != "$dbranch" ]]; then
    echo "base is '$base', not '$dbranch' (stacked, its parent hasn't merged); skipping"
    skipped+=("[$repo] #$n (stacked on $base)"); continue
  fi

  state="$(merge_state "$repo" "$n")"
  echo "merge state: $state"

  if [[ "$state" == "DIRTY" ]]; then
    echo "merge conflicts; resolve manually"; skipped+=("[$repo] #$n (conflicts)")
    ask "Continue with the remaining PRs?" && continue || break
  fi

  if [[ "$state" == "BEHIND" ]]; then
    old="$(pr_field "$repo" "$n" headRefOid)"
    echo "branch is behind $dbranch -> Update branch"
    upd=(gh pr update-branch -R "$repo" "$n")
    [[ "$UPDATE_REBASE" -eq 1 ]] && upd+=(--rebase)
    if ! "${upd[@]}"; then
      skipped+=("[$repo] #$n (update-branch failed)")
      ask "Continue with the remaining PRs?" && continue || break
    fi
    wait_for_new_head "$repo" "$n" "$old" || echo "warning: head SHA didn't change after update"
  fi

  echo "waiting for checks..."
  if ! wait_for_checks "$repo" "$n"; then
    echo "checks failed or never reported."
    echo "Reminder: a PR merges on its own diff; pre-existing breakage on untouched deployments is not this PR's."
    if ! ask "Attempt merge anyway (branch protection still applies)?"; then
      skipped+=("[$repo] #$n (checks)")
      ask "Continue with the remaining PRs?" && continue || break
    fi
  fi

  mrg=(gh pr merge "$n" "--$METHOD" -R "$repo")
  [[ "$DELETE_BRANCH" -eq 1 ]] && mrg+=(--delete-branch)
  if "${mrg[@]}"; then
    merged+=("[$repo] #$n")
  else
    echo "merge of [$repo] #$n failed"
    skipped+=("[$repo] #$n (merge failed)")
    ask "Continue with the remaining PRs?" && continue || break
  fi
done

echo
echo "Merged : ${merged[*]:-none}"
echo "Skipped: ${skipped[*]:-none}"
