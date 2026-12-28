#!/bin/bash
# Line-buffer stdout/stderr when piped (e.g. install.sh | tee) so per-repo
# progress appears immediately instead of sitting in a full buffer for minutes.
if [[ -z "${_GIT_PULL_ALL_LINEBUF:-}" ]] && [[ ! -t 1 ]]; then
  if command -v stdbuf >/dev/null 2>&1; then
    export _GIT_PULL_ALL_LINEBUF=1
    exec stdbuf -oL -eL bash "$0" "$@"
  fi
fi

# --- Configuration ---
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIRECTORIES_FILE="directories.txt" # Relative to cwd; falls back to SCRIPT_DIR
SKIP_CLEAN_CHECK=false             # Set to true to skip checking for local changes
STASHED=false                      # Default value for stashing changes
debug_mode=false                   # Default value for debug mode
convert_ssh_to_https=false         # Default value for converting SSH to HTTPS
show_details=false                 # Default value for showing repository details (true only with --verbose)
show_verbose=false                 # Show full per-repo verbose output (restores old default)
status_only=false                  # Scan only; print JSON; never pull
PROGRESS_BAR_WIDTH=10              # ASCII bar width for [####------] style progress
PROGRESS_NAME_WIDTH=40             # Truncate/pad repo basenames in progress lines
PROGRESS_REASON_WIDTH=80           # Max chars for one-line error reasons under progress
LAST_PULL_REASON=""                # Set by git_pull_directory for status=error summaries

# --- Parse Command-Line Arguments ---
while [[ $# -gt 0 ]]; do
  case $1 in
    --stash)
      STASHED=true
      shift
      ;;
    --debug)
      debug_mode=true
      shift
      ;;
    --convert-ssh-to-https)
      convert_ssh_to_https=true
      shift
      ;;
    --no-detail)
      show_details=false
      shift
      ;;
    --summary-only)
      show_details=false
      shift
      ;;
    --verbose|--detail)
      show_verbose=true
      show_details=true
      shift
      ;;
    --status-only)
      status_only=true
      shift
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [[ "$status_only" != "true" ]]; then
  echo "================================"
  echo "Git Pull All Repositories Script"
  echo "================================"
  echo "This script scans directories for Git repositories and pulls updates."
  echo
fi

# Prefer cwd directories.txt (callers often cd first); else the copy beside this script.
if [[ ! -f "$DIRECTORIES_FILE" && -f "$SCRIPT_DIR/directories.txt" ]]; then
  DIRECTORIES_FILE="$SCRIPT_DIR/directories.txt"
fi

# --- Functions ---

# Arrays to store repositories by status
declare -a actually_pulled_repos=()
declare -a already_up_to_date_repos=()
declare -a local_changes_repos=()
declare -a no_branch_repos=()
declare -a repo_not_found_repos=()
declare -a other_problems_repos=()
declare -a skipped_worktree_repos=()

# Function to add repo to the appropriate array with its message
add_to_status_array() {
  local repo="$1"
  local status="$2"
  local message="$3"
  
  case "$status" in
    "pulled")
      actually_pulled_repos+=("$repo: $message")
      ;;
    "up-to-date")
      already_up_to_date_repos+=("$repo: $message")
      ;;
    "local-changes")
      local_changes_repos+=("$repo: $message")
      ;;
    "no-branch")
      no_branch_repos+=("$repo: $message")
      ;;
    "repo-not-found")
      repo_not_found_repos+=("$repo: $message")
      ;;
    "other-problem")
      other_problems_repos+=("$repo: $message")
      ;;
    "skipped-worktree")
      skipped_worktree_repos+=("$repo: $message")
      ;;
  esac
}

# ASCII bar from i/N, e.g. [####------]
progress_bar() {
  local i="$1"
  local n="$2"
  local width="${3:-$PROGRESS_BAR_WIDTH}"
  local filled=0
  if [[ "$n" -gt 0 ]]; then
    filled=$(( (i * width) / n ))
  fi
  local empty=$(( width - filled ))
  local bar=""
  local j
  for ((j = 0; j < filled; j++)); do
    bar+="#"
  done
  for ((j = 0; j < empty; j++)); do
    bar+="-"
  done
  printf '[%s]' "$bar"
}

# Short label for git_pull_directory return codes
progress_label_for_status() {
  case "$1" in
    0) printf 'up-to-date' ;;
    1) printf 'error' ;;
    2) printf 'updated' ;;
    3) printf 'no-branch' ;;
    4) printf 'local-changes' ;;
    5) printf 'not-found' ;;
    6) printf 'skipped-worktree' ;;
    *) printf 'unknown' ;;
  esac
}

# Truncate a repo basename for the progress column
truncate_progress_name() {
  local name="$1"
  local max="${2:-$PROGRESS_NAME_WIDTH}"
  if [[ ${#name} -gt $max ]]; then
    printf '%s' "${name:0:$((max - 3))}..."
  else
    printf '%s' "$name"
  fi
}

# Build the common prefix: [####------] [ 12/47] pulling  my-service
format_progress_prefix() {
  local i="$1"
  local n="$2"
  local name="$3"
  local bar display
  bar=$(progress_bar "$i" "$n")
  display=$(truncate_progress_name "$name")
  printf '%s [%3d/%d] pulling  %-*s' "$bar" "$i" "$n" "$PROGRESS_NAME_WIDTH" "$display"
}

# Print "in progress" line before a blocking git pull. Always ends with a
# newline so line-buffered stdout (and stdbuf -oL through pipes/tee) flushes
# before git pull runs — that is what makes a hung repo visible.
print_progress_start() {
  local i="$1"
  local n="$2"
  local name="$3"
  local prefix
  prefix=$(format_progress_prefix "$i" "$n" "$name")
  printf '%s in-progress\n' "$prefix"
}

# Finish with a short result label on its own line (same prefix for easy scanning).
print_progress_done() {
  local i="$1"
  local n="$2"
  local name="$3"
  local status="$4"
  local prefix label
  prefix=$(format_progress_prefix "$i" "$n" "$name")
  label=$(progress_label_for_status "$status")
  printf '%s %s\n' "$prefix" "$label"
}

# One truncated reason line under an error progress result (summary mode only).
# Indented to sit under the "pulling" column.
print_progress_error_reason() {
  local reason="$1"
  local max="${2:-$PROGRESS_REASON_WIDTH}"
  # First line only; collapse runs of whitespace for a single clean row.
  reason="${reason%%$'\n'*}"
  reason="${reason//$'\r'/ }"
  reason="${reason//$'\t'/ }"
  while [[ "$reason" == *"  "* ]]; do
    reason="${reason//  / }"
  done
  reason="${reason#"${reason%%[![:space:]]*}"}"
  reason="${reason%"${reason##*[![:space:]]}"}"
  [[ -z "$reason" ]] && return 0
  if [[ ${#reason} -gt $max ]]; then
    reason="${reason:0:$((max - 3))}..."
  fi
  printf '           %s\n' "$reason"
}

# Record a short reason for the most recent pull (used when status is error).
set_last_pull_reason() {
  LAST_PULL_REASON="$1"
}

# Archive incidental npm lockfile edits before pulling. Return 4 for source or
# staged changes so the caller keeps the normal local-changes skip behavior.
archive_npm_lockfiles() {
  local changes="$1"
  local entry path git_dir backup_dir current_changes
  local -a lockfiles=()

  while IFS= read -r entry; do
    case "${entry:0:2}" in
      " M"|"??") ;;
      *) return 4 ;;
    esac
    path="${entry:3}"
    case "$path" in
      package-lock.json|*/package-lock.json) ;;
      *) return 4 ;;
    esac
    # Quoted/special paths, deletions, and symlinks are left for manual review.
    if [[ ! -f "$path" || -L "$path" ]]; then
      return 4
    fi
    lockfiles+=("$path")
  done <<< "$changes"

  if ! git_dir=$(git rev-parse --absolute-git-dir) ||
     ! mkdir -p "$git_dir/lockfile-backups" ||
     ! backup_dir=$(mktemp -d "$git_dir/lockfile-backups/$(date +%Y%m%d-%H%M%S).XXXXXX"); then
    set_last_pull_reason "Could not create lockfile backup; pull skipped"
    return 1
  fi

  # Finish every backup before clearing any local file.
  for path in "${lockfiles[@]}"; do
    if ! mkdir -p "$backup_dir/files/$(dirname "$path")" ||
       ! cp -p "$path" "$backup_dir/files/$path"; then
      set_last_pull_reason "Could not save lockfile backup at $backup_dir; pull skipped"
      return 1
    fi
  done
  if ! printf '%s\n' "$changes" > "$backup_dir/status.txt" ||
     ! git rev-parse HEAD > "$backup_dir/head.txt" ||
     ! git --literal-pathspecs diff --binary -- "${lockfiles[@]}" > "$backup_dir/changes.patch"; then
    set_last_pull_reason "Could not finish lockfile backup at $backup_dir; pull skipped"
    return 1
  fi

  # A developer or another process may have edited files during the backup.
  if ! current_changes=$(git status --porcelain=v1 --untracked-files=all) ||
     [[ "$current_changes" != "$changes" ]]; then
    set_last_pull_reason "Local changes changed during lockfile backup; pull skipped"
    return 1
  fi
  for path in "${lockfiles[@]}"; do
    if ! cmp -s "$path" "$backup_dir/files/$path"; then
      set_last_pull_reason "Lockfile changed during backup; pull skipped"
      return 1
    fi
  done

  printf '  Lockfile changes saved to %s\n' "$backup_dir"
  for path in "${lockfiles[@]}"; do
    if git --literal-pathspecs ls-files --error-unmatch -- "$path" > /dev/null 2>&1; then
      if ! git --literal-pathspecs restore --worktree -- "$path"; then
        set_last_pull_reason "Could not clear lockfile edit; backup at $backup_dir"
        return 1
      fi
    elif ! rm -- "$path"; then
      set_last_pull_reason "Could not clear untracked lockfile; backup at $backup_dir"
      return 1
    fi
  done
  return 0
}

# Function to perform git pull in a given directory
git_pull_directory() {
  local dir="$1"
  local pull_status=0
  local details=""
  local repo_status_message=""
  local local_changes cleanup_status
  LAST_PULL_REASON=""

  # Linked worktrees use a .git file (gitdir: ...); skip them — do not auto-pull WIP trees.
  if [[ -d "$dir" && -f "$dir/.git" ]]; then
    details+="Skipping linked worktree: $dir\n"
    if [[ "$show_details" == "true" ]]; then
      echo "Skipping linked worktree: $dir"
    fi
    set_last_pull_reason "Skipped linked worktree"
    add_to_status_array "$dir" "skipped-worktree" "Skipped linked worktree"
    return 6
  fi

  if [[ -d "$dir" && -d "$dir/.git" ]]; then
    details+="Processing Git repository: $dir\n"
    details+="--------------------------\n"
    
    if [[ "$show_details" == "true" ]]; then
      echo
      echo "Processing Git repository: $dir"
      echo "--------------------------"
    fi
    
    if ! cd "$dir"; then
      set_last_pull_reason "Could not enter directory: $dir"
      return 1
    fi

    # Extract GitHub URL
    github_url=$(git remote get-url origin 2>/dev/null)
    if [[ -n "$github_url" ]]; then
      details+="GitHub URL: $github_url\n"
      repo_status_message="[GitHub URL: $github_url]"
      
      if [[ "$show_details" == "true" ]]; then
        echo "GitHub URL: $github_url"
      fi

      # Convert SSH to HTTPS if the flag is set
      if [[ "$convert_ssh_to_https" == "true" && "$github_url" =~ ^git@github.com:(.*) ]]; then
        https_url="https://github.com/${BASH_REMATCH[1]}"
        git remote set-url origin "$https_url"
        details+="  Converted remote URL from SSH to HTTPS: $https_url\n"
        
        if [[ "$show_details" == "true" ]]; then
          echo "  Converted remote URL from SSH to HTTPS: $https_url"
        fi
      fi
    else
      details+="No GitHub URL found for this repository.\n"
      repo_status_message="[No GitHub URL found]"
      
      if [[ "$show_details" == "true" ]]; then
        echo "No GitHub URL found for this repository."
      fi
    fi

    # Check if the repository has a branch
    current_branch=$(git rev-parse --abbrev-ref HEAD 2>/dev/null)
    if [[ -z "$current_branch" || "$current_branch" == "HEAD" ]]; then
      details+="  No branch found, so skipping\n"
      
      if [[ "$show_details" == "true" ]]; then
        echo "  No branch found, so skipping"
      fi
      
      cd - > /dev/null || return 1
      add_to_status_array "$dir" "no-branch" "$repo_status_message - No branch found"
      return 3  # Return code for no branch
    fi

    # Check for local changes
    if [[ "$SKIP_CLEAN_CHECK" == "false" ]]; then
      if ! local_changes=$(git status --porcelain=v1 --untracked-files=all); then
        set_last_pull_reason "Could not inspect local changes; pull skipped"
        cd - > /dev/null || true
        add_to_status_array "$dir" "other-problem" "$repo_status_message - $LAST_PULL_REASON"
        return 1
      fi
      if [[ -n "$local_changes" ]]; then
        if archive_npm_lockfiles "$local_changes"; then
          cleanup_status=0
        else
          cleanup_status=$?
        fi
        if [[ "$cleanup_status" -eq 1 ]]; then
          cd - > /dev/null || true
          add_to_status_array "$dir" "other-problem" "$repo_status_message - $LAST_PULL_REASON"
          return 1
        fi
      else
        cleanup_status=0
      fi
      if [[ "$cleanup_status" -eq 4 ]]; then
        details+="  Warning: Local changes exist in $dir. Git pull may fail.\n"
        details+="  Consider committing or stashing your changes.\n"
        
        if [[ "$show_details" == "true" ]]; then
          echo "  Warning: Local changes exist in $dir. Git pull may fail."
          echo "  Consider committing or stashing your changes."
        fi
        
        cd - > /dev/null || return 1
        add_to_status_array "$dir" "local-changes" "$repo_status_message - Local changes exist"
        return 4  # Return code for local changes
      fi
    fi

    details+="  Performing git pull...\n"
    
    if [[ "$show_details" == "true" ]]; then
      echo "  Performing git pull..."
    fi
    
    # Update logic to track actual pull status
    pull_output=$(git pull 2>&1)
    pull_exit_code=$?
    
    if echo "$pull_output" | grep -q "There is no tracking information for the current branch."; then
      details+="  Error: Untracked branch detected in $dir. Skipping.\n"
      
      if [[ "$show_details" == "true" ]]; then
        echo "  Error: Untracked branch detected in $dir. Skipping."
      fi
      
      cd - > /dev/null || return 1
      add_to_status_array "$dir" "no-branch" "$repo_status_message - Untracked branch"
      return 3  # Return code for no branch
    elif echo "$pull_output" | grep -q -E "remote: Repository not found|fatal: repository.*not found"; then
      details+="  Error: Repository not found: $github_url\n"
      details+="  $pull_output\n"
      
      if [[ "$show_details" == "true" ]]; then
        echo "  Error: Repository not found: $github_url"
        echo "  $pull_output"
      fi
      
      cd - > /dev/null || return 1
      add_to_status_array "$dir" "repo-not-found" "$repo_status_message - Repository not found"
      return 5  # Return code for repository not found
    elif echo "$pull_output" | grep -q "Already up to date."; then
      details+="  Repository is already up to date.\n"
      
      if [[ "$show_details" == "true" ]]; then
        echo "  Repository is already up to date."
      fi
      
      cd - > /dev/null || return 1
      add_to_status_array "$dir" "up-to-date" "$repo_status_message - Already up to date"
      return 0
    elif [ $pull_exit_code -ne 0 ]; then
      details+="  Error while pulling repository $dir.\n"
      details+="  $pull_output\n"
      
      if [[ "$show_details" == "true" ]]; then
        echo "  Error while pulling repository $dir."
        echo "  $pull_output"
      fi
      
      set_last_pull_reason "$pull_output"
      cd - > /dev/null || true
      add_to_status_array "$dir" "other-problem" "$repo_status_message - Error: $pull_output"
      return 1
    else
      details+="  Successfully pulled changes in $dir.\n"
      
      if [[ "$show_details" == "true" ]]; then
        echo "  Successfully pulled changes in $dir."
      fi
      
      if [[ "$STASHED" == "true" ]]; then
        details+="  Applying stashed changes in $dir...\n"
        
        if [[ "$show_details" == "true" ]]; then
          echo "  Applying stashed changes in $dir..."
        fi
        
        git stash pop --index --quiet
      fi
      
      cd - > /dev/null || return 1
      add_to_status_array "$dir" "pulled" "$repo_status_message - Successfully pulled changes"
      return 2  # Special code for actual changes pulled
    fi

    if [[ "$show_details" == "true" ]]; then
      echo
    fi
  else
    details+="Error: '$dir' is not a valid Git repository.\n"
    
    if [[ "$show_details" == "true" ]]; then
      echo "Error: '$dir' is not a valid Git repository."
    fi
    
    set_last_pull_reason "Not a valid Git repository"
    add_to_status_array "$dir" "other-problem" "Not a valid Git repository"
    return 1
  fi
}

# --- Status-only helpers (no fetch, no pull) ---------------------------------

# Classify one clone using local refs only. Prints: status|path|reason|branch|ahead|behind
# status is one of: ok ahead behind diverged dirty no_upstream error
classify_repo_status() {
  local dir="$1"
  local branch upstream porcelain ahead behind reason ab_out

  if [[ ! -d "$dir/.git" ]]; then
    printf '%s\n' "error|$dir|not a git repository||0|0"
    return 0
  fi

  if ! branch=$(git -C "$dir" rev-parse --abbrev-ref HEAD 2>/dev/null); then
    printf '%s\n' "error|$dir|could not read HEAD||0|0"
    return 0
  fi
  if [[ -z "$branch" || "$branch" == "HEAD" ]]; then
    printf '%s\n' "no_upstream|$dir|detached HEAD|$branch|0|0"
    return 0
  fi

  porcelain=$(git -C "$dir" status --porcelain=v1 --untracked-files=all 2>/dev/null || true)
  upstream=$(git -C "$dir" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null || true)
  ahead=0
  behind=0
  if [[ -n "$upstream" ]]; then
    ab_out=$(git -C "$dir" rev-list --left-right --count 'HEAD...@{upstream}' 2>/dev/null || true)
    if [[ "$ab_out" =~ ^([0-9]+)[[:space:]]+([0-9]+)$ ]]; then
      ahead="${BASH_REMATCH[1]}"
      behind="${BASH_REMATCH[2]}"
    fi
  fi

  if [[ -n "$porcelain" ]]; then
    reason="dirty"
    if [[ -n "$upstream" && ( "$ahead" -gt 0 || "$behind" -gt 0 ) ]]; then
      reason="dirty; ahead $ahead behind $behind vs $upstream"
    fi
    printf '%s\n' "dirty|$dir|$reason|$branch|$ahead|$behind"
    return 0
  fi

  if [[ -z "$upstream" ]]; then
    printf '%s\n' "no_upstream|$dir|no upstream configured|$branch|0|0"
    return 0
  fi

  if [[ "$ahead" -gt 0 && "$behind" -gt 0 ]]; then
    printf '%s\n' "diverged|$dir|ahead $ahead behind $behind vs $upstream|$branch|$ahead|$behind"
  elif [[ "$behind" -gt 0 ]]; then
    printf '%s\n' "behind|$dir|behind $behind vs $upstream|$branch|$ahead|$behind"
  elif [[ "$ahead" -gt 0 ]]; then
    printf '%s\n' "ahead|$dir|ahead $ahead vs $upstream|$branch|$ahead|$behind"
  else
    printf '%s\n' "ok|$dir|in sync with $upstream|$branch|0|0"
  fi
}

# Emit machine-readable JSON for --status-only. Exit 0 when the scan itself ran.
emit_status_json() {
  local -a repo_list=("$@")
  local tmp line status path reason branch ahead behind
  tmp=$(mktemp -t repo-current-status.XXXXXX) || {
    echo '{"ok":false,"error":"mktemp failed"}' >&2
    return 1
  }

  {
    printf 'scanned\t%d\n' "${#repo_list[@]}"
    for path in "${repo_list[@]}"; do
      line=$(classify_repo_status "$path")
      IFS='|' read -r status path reason branch ahead behind <<<"$line"
      printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$status" "$path" "$reason" "$branch" "$ahead" "$behind"
    done
  } >"$tmp"

  python3 - "$tmp" <<'PY'
import json, sys
path = sys.argv[1]
buckets = {
    "ok": [], "behind": [], "ahead": [], "diverged": [],
    "dirty": [], "no_upstream": [], "error": [],
}
scanned = 0
with open(path, encoding="utf-8") as f:
    first = f.readline().rstrip("\n")
    if first.startswith("scanned\t"):
        scanned = int(first.split("\t", 1)[1])
    for line in f:
        line = line.rstrip("\n")
        if not line:
            continue
        parts = line.split("\t", 5)
        while len(parts) < 6:
            parts.append("")
        status, repo, reason, branch, ahead, behind = parts
        entry = {
            "path": repo,
            "reason": reason,
            "branch": branch or None,
            "ahead": int(ahead or 0),
            "behind": int(behind or 0),
        }
        if status not in buckets:
            status = "error"
        buckets[status].append(entry)
totals = {k: len(v) for k, v in buckets.items()}
totals["scanned"] = scanned
# `ok` is the run flag; repo lists live under `repos` (including repos.ok).
out = {"ok": True, "scanned": scanned, "totals": totals, "repos": buckets}
print(json.dumps(out, ensure_ascii=False, separators=(",", ":")))
PY
  local rc=$?
  rm -f "$tmp"
  return "$rc"
}

# --- Main Script ---

# Fix repository counting logic
repos_processed=0
repos_with_problems=0
repos_already_up_to_date=0
repos_actually_pulled=0
repos_local_changes=0
repos_no_branch=0
repos_not_found=0
repos_other_problems=0
repos_skipped_worktrees=0

# Store repo paths to process them outside the find subshell
declare -a repo_dirs

# Check if the directories file exists and is not empty
if [[ ! -f "$DIRECTORIES_FILE" ]]; then
  if [[ "$status_only" == "true" ]]; then
    echo '{"ok":false,"error":"directories file missing","path":"'"$DIRECTORIES_FILE"'"}'
    exit 0
  fi
  echo "Warning: The directories file '$DIRECTORIES_FILE' does not exist."
  echo "Creating an empty '$DIRECTORIES_FILE' file. Please add directories to this file."
  touch "$DIRECTORIES_FILE"
  exit 1
elif [[ ! -s "$DIRECTORIES_FILE" ]]; then
  if [[ "$status_only" == "true" ]]; then
    python3 -c 'import json; print(json.dumps({"ok":True,"scanned":0,"totals":{"scanned":0,"ok":0,"behind":0,"ahead":0,"diverged":0,"dirty":0,"no_upstream":0,"error":0},"repos":{"ok":[],"behind":[],"ahead":[],"diverged":[],"dirty":[],"no_upstream":[],"error":[]}},separators=(",",":")))'
    exit 0
  fi
  echo "Warning: The directories file '$DIRECTORIES_FILE' is empty."
  echo "Please add directories to this file."
  exit 1
fi

# Add debug log to confirm the script is reading the directories file
if [[ "$debug_mode" == "true" ]]; then
  echo "DEBUG: Reading directories file: $DIRECTORIES_FILE"
  cat "$DIRECTORIES_FILE"
fi

# Add debug log to confirm the content of the directories file
if [[ "$debug_mode" == "true" ]]; then
  echo "DEBUG: Content of directories file:"
  cat "$DIRECTORIES_FILE"
fi

# Add debug log to confirm the loop starts
if [[ "$debug_mode" == "true" ]]; then
  echo "DEBUG: Starting to process directories from $DIRECTORIES_FILE"
fi

# Ensure each line is trimmed and expanded correctly
while IFS= read -r raw_directory; do
  # Expand $HOME and other variables
  expanded_dir=$(eval echo "$raw_directory")

  if [[ "$debug_mode" == "true" ]]; then
    echo "DEBUG: Expanded directory: '$expanded_dir'"
  fi

  # Skip empty lines and comments
  if [[ -n "$expanded_dir" && ! "$expanded_dir" =~ ^# ]]; then
    if [[ "$status_only" != "true" ]]; then
      echo "Scanning directory: $expanded_dir for Git repositories..."
    fi

    # Add debug log to confirm the find command is executed
    if [[ "$debug_mode" == "true" ]]; then
      echo "DEBUG: Executing find command in directory: '$expanded_dir'" >&2
    fi

    # Find directories that contain a .git entry (i.e. repo roots) and prune
    # at that boundary so we don't descend into nested/vendored repos such as
    # terraform's .terraform/modules/<name>/.git.
    while IFS= read -r -d $'\0' repo_dir; do
      if [[ "$debug_mode" == "true" ]]; then
        echo "DEBUG: Found repository at $repo_dir" >&2
      fi
      if [[ -d "$repo_dir" ]]; then
        # Linked worktrees have a .git file, not a .git directory — skip them.
        if [[ -f "$repo_dir/.git" ]]; then
          if [[ "$debug_mode" == "true" ]]; then
            echo "DEBUG: Skipping linked worktree: $repo_dir" >&2
          fi
          skipped_worktree_repos+=("$repo_dir: Skipped linked worktree")
          continue
        fi
        if [[ "$debug_mode" == "true" ]]; then
          echo "DEBUG: Adding repository directory to process: $repo_dir" >&2
        fi
        # Store repo paths instead of processing immediately
        repo_dirs+=("$repo_dir")
      else
        if [[ "$debug_mode" == "true" ]]; then
          echo "DEBUG: Skipping invalid directory: $repo_dir" >&2
        fi
      fi
    done < <(find "$expanded_dir" -type d \( -exec test -e {}/.git \; \) -prune -print0)

    # Add debug log if no repositories are found
    if [[ "$debug_mode" == "true" ]]; then
      git_dirs_count=$(find "$expanded_dir" -type d \( -exec test -e {}/.git \; \) -prune -print | wc -l)
      if [[ $git_dirs_count -eq 0 ]]; then
        echo "DEBUG: No repositories found in $expanded_dir"
      else
        echo "DEBUG: Total repositories found: $git_dirs_count"
      fi
    fi
  fi

done < "$DIRECTORIES_FILE"

# Process all repositories outside the subshell
if [[ "$debug_mode" == "true" ]]; then
  echo "DEBUG: Processing ${#repo_dirs[@]} repositories"
fi

repos_skipped_worktrees=${#skipped_worktree_repos[@]}
if [[ "$status_only" == "true" ]]; then
  emit_status_json "${repo_dirs[@]}"
  exit 0
fi

if [[ "$repos_skipped_worktrees" -gt 0 ]]; then
  echo "Skipping $repos_skipped_worktrees linked worktree(s) (not primary clones)."
fi

total_repos=${#repo_dirs[@]}
if [[ "$total_repos" -gt 0 ]]; then
  echo "Pulling $total_repos repositories..."
  echo
fi

for repo_dir in "${repo_dirs[@]}"; do
  repos_processed=$((repos_processed + 1))
  repo_basename=$(basename "$repo_dir")
  print_progress_start "$repos_processed" "$total_repos" "$repo_basename"
  git_pull_directory "$repo_dir"
  pull_status=$?
  print_progress_done "$repos_processed" "$total_repos" "$repo_basename" "$pull_status"
  # In summary mode, surface one truncated reason under error results so you
  # don't need --verbose just to see why a pull failed.
  if [[ "$pull_status" -eq 1 && "$show_details" == "false" && -n "$LAST_PULL_REASON" ]]; then
    print_progress_error_reason "$LAST_PULL_REASON"
  fi
  
  case $pull_status in
    0)
      # Repository already up to date
      repos_already_up_to_date=$((repos_already_up_to_date + 1))
      ;;
    1)
      # Problem with pull (other errors)
      repos_with_problems=$((repos_with_problems + 1))
      repos_other_problems=$((repos_other_problems + 1))
      ;;
    2)
      # Actual changes were pulled
      repos_actually_pulled=$((repos_actually_pulled + 1))
      ;;
    3)
      # No branch or untracked branch
      repos_with_problems=$((repos_with_problems + 1))
      repos_no_branch=$((repos_no_branch + 1))
      ;;
    4)
      # Local changes
      repos_with_problems=$((repos_with_problems + 1))
      repos_local_changes=$((repos_local_changes + 1))
      ;;
    5)
      # Repository not found
      repos_with_problems=$((repos_with_problems + 1))
      repos_not_found=$((repos_not_found + 1))
      ;;
    6)
      # Linked worktree skipped (defense in depth if one reaches the pull loop)
      repos_skipped_worktrees=$((repos_skipped_worktrees + 1))
      ;;
  esac
done

# Add debug log to confirm the loop has finished
if [[ "$debug_mode" == "true" ]]; then
  echo "DEBUG: Finished processing directories from $DIRECTORIES_FILE"
fi

# Add two blank lines after processing the last repository for better readability
echo
echo

# Extract the brief "why" stored in each entry's message. Entries look like
# "<path>: [GitHub URL: ...] - <reason>" (or "<path>: Not a valid Git repository").
# Falls back to the raw message when the "] - " marker is absent. First line
# only, capped at 80 chars.
extract_reason() {
  local entry="$1"
  local msg="${entry#*: }"
  local reason="${msg##*] - }"
  reason="${reason%%$'\n'*}"
  [[ ${#reason} -gt 80 ]] && reason="${reason:0:77}..."
  printf '%s' "$reason"
}

# Collapse $HOME prefix to ~ so affected-repo lines stay scannable.
display_repo_path() {
  local path="$1"
  if [[ -n "$HOME" && "$path" == "$HOME"/* ]]; then
    printf '~%s' "${path#"$HOME"}"
  else
    printf '%s' "$path"
  fi
}

# Compact affected-only summary (default: no flag)
if [[ "$show_verbose" == "false" && "$show_details" == "false" ]]; then
  echo "=== AFFECTED REPOSITORIES ==="
  echo

  if [[ ${#actually_pulled_repos[@]} -gt 0 ]]; then
    echo "Successfully pulled (${#actually_pulled_repos[@]}):"
    for entry in "${actually_pulled_repos[@]}"; do
      repo_path="${entry%%:*}"
      display_path=$(display_repo_path "$repo_path")
      url=$(echo "$entry" | grep -oE 'https?://[^[:space:]]+' | sed 's/]$//' | head -1)
      [[ -z "$url" ]] && url=$(echo "$entry" | grep -oE 'git@[^[:space:]]+' | sed 's/]$//' | head -1)
      echo "  - $display_path  $url"
    done
    echo
  fi

  if [[ ${#local_changes_repos[@]} -gt 0 ]]; then
    echo "Local changes - pull skipped (${#local_changes_repos[@]}):"
    for entry in "${local_changes_repos[@]}"; do
      repo_path="${entry%%:*}"
      display_path=$(display_repo_path "$repo_path")
      url=$(echo "$entry" | grep -oE 'https?://[^[:space:]]+' | sed 's/]$//' | head -1)
      [[ -z "$url" ]] && url=$(echo "$entry" | grep -oE 'git@[^[:space:]]+' | sed 's/]$//' | head -1)
      echo "  - $display_path  $url  ($(extract_reason "$entry"))"
    done
    echo
  fi

  if [[ ${#no_branch_repos[@]} -gt 0 ]]; then
    echo "No branch or untracked (${#no_branch_repos[@]}):"
    for entry in "${no_branch_repos[@]}"; do
      repo_path="${entry%%:*}"
      display_path=$(display_repo_path "$repo_path")
      url=$(echo "$entry" | grep -oE 'https?://[^[:space:]]+' | sed 's/]$//' | head -1)
      [[ -z "$url" ]] && url=$(echo "$entry" | grep -oE 'git@[^[:space:]]+' | sed 's/]$//' | head -1)
      echo "  - $display_path  $url  ($(extract_reason "$entry"))"
    done
    echo
  fi

  if [[ ${#repo_not_found_repos[@]} -gt 0 ]]; then
    echo "Repository not found (${#repo_not_found_repos[@]}):"
    for entry in "${repo_not_found_repos[@]}"; do
      repo_path="${entry%%:*}"
      display_path=$(display_repo_path "$repo_path")
      url=$(echo "$entry" | grep -oE 'https?://[^[:space:]]+' | sed 's/]$//' | head -1)
      [[ -z "$url" ]] && url=$(echo "$entry" | grep -oE 'git@[^[:space:]]+' | sed 's/]$//' | head -1)
      echo "  - $display_path  $url  ($(extract_reason "$entry"))"
    done
    echo
  fi

  if [[ ${#other_problems_repos[@]} -gt 0 ]]; then
    echo "Other problems (${#other_problems_repos[@]}):"
    for entry in "${other_problems_repos[@]}"; do
      repo_path="${entry%%:*}"
      display_path=$(display_repo_path "$repo_path")
      url=$(echo "$entry" | grep -oE 'https?://[^[:space:]]+' | sed 's/]$//' | head -1)
      [[ -z "$url" ]] && url=$(echo "$entry" | grep -oE 'git@[^[:space:]]+' | sed 's/]$//' | head -1)
      echo "  - $display_path  $url  ($(extract_reason "$entry"))"
    done
    echo
  fi
fi

# Verbose full summary (old default, enabled with --verbose/--detail)
if [[ "$show_details" == "true" ]]; then
  echo "=== REPOSITORIES SUMMARY BY STATUS ==="
  echo

  if [[ ${#actually_pulled_repos[@]} -gt 0 ]]; then
    echo "Successfully pulled changes (${#actually_pulled_repos[@]} repositories):"
    for repo in "${actually_pulled_repos[@]}"; do
      echo "  - $repo"
    done
    echo
  fi

  if [[ ${#already_up_to_date_repos[@]} -gt 0 ]]; then
    echo "Already up to date (${#already_up_to_date_repos[@]} repositories):"
    for repo in "${already_up_to_date_repos[@]}"; do
      echo "  - $repo"
    done
    echo
  fi

  if [[ ${#local_changes_repos[@]} -gt 0 ]]; then
    echo "Repositories with local changes (${#local_changes_repos[@]}):"
    for repo in "${local_changes_repos[@]}"; do
      echo "  - $repo"
    done
    echo
  fi

  if [[ ${#no_branch_repos[@]} -gt 0 ]]; then
    echo "Repositories with no branch or untracked branch (${#no_branch_repos[@]}):"
    for repo in "${no_branch_repos[@]}"; do
      echo "  - $repo"
    done
    echo
  fi

  if [[ ${#repo_not_found_repos[@]} -gt 0 ]]; then
    echo "Repositories not found (${#repo_not_found_repos[@]}):"
    for repo in "${repo_not_found_repos[@]}"; do
      echo "  - $repo"
    done
    echo
  fi

  if [[ ${#other_problems_repos[@]} -gt 0 ]]; then
    echo "Repositories with other problems (${#other_problems_repos[@]}):"
    for repo in "${other_problems_repos[@]}"; do
      echo "  - $repo"
    done
    echo
  fi
fi

# Final output
echo "Finished processing directories."
echo "Total repositories processed: $repos_processed"
echo "Total repositories with actual changes pulled: $repos_actually_pulled"
echo "Total repositories with problems: $repos_with_problems"
echo "  - Total repositories with local changes: $repos_local_changes"
echo "  - Total repositories with no branch: $repos_no_branch"
echo "  - Total repositories not found: $repos_not_found"
echo "  - Total repositories with other problems: $repos_other_problems"
echo "Total linked worktrees skipped: $repos_skipped_worktrees"
echo "Total repositories already up to date: $repos_already_up_to_date"

# Show mode tips at the end
if [[ "$show_verbose" == "false" && "$show_details" == "false" && ${#repo_dirs[@]} -gt 0 ]]; then
  echo
  echo "Verbose output: ./$(basename "$0") --verbose"
  echo "Counts only:    ./$(basename "$0") --no-detail"
fi

exit 0
