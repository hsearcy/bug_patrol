#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Load .env if present
if [ -f "$SCRIPT_DIR/.env" ]; then
  set -a
  source "$SCRIPT_DIR/.env"
  set +a
fi

STATE_DIR="$SCRIPT_DIR/.state"
LOG_DIR="$SCRIPT_DIR/logs"
LOCK_FILE="$SCRIPT_DIR/.lock"
PROJECTS_FILE="$SCRIPT_DIR/projects.conf"
LOG_FILE="$LOG_DIR/patrol-$(date +%Y-%m-%d).log"
MAX_ERRORS_PER_PROJECT="${MAX_ERRORS_PER_PROJECT:-2}"
BUGSNAG_API="https://api.bugsnag.com"
DRY_RUN=false

# Parse flags
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) DRY_RUN=true; shift ;;
    *) echo "Unknown option: $1"; exit 1 ;;
  esac
done

log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG_FILE"
}

# --- Preflight checks ---

if [ -z "${BUGSNAG_API_TOKEN:-}" ]; then
  echo "Error: BUGSNAG_API_TOKEN is not set."
  exit 1
fi

for cmd in claude jq curl gh; do
  if ! command -v "$cmd" &>/dev/null; then
    echo "Error: '$cmd' is not installed."
    exit 1
  fi
done

if [ ! -f "$PROJECTS_FILE" ]; then
  echo "Error: No projects config at $PROJECTS_FILE"
  echo "Run install.sh first."
  exit 1
fi

mkdir -p "$STATE_DIR" "$LOG_DIR"

# --- Lock to prevent concurrent runs ---

if command -v flock &>/dev/null; then
  exec 200>"$LOCK_FILE"
  if ! flock -n 200; then
    echo "Another bug-patrol instance is running. Exiting."
    exit 0
  fi
else
  # macOS fallback: mkdir-based lock
  if ! mkdir "$LOCK_FILE.d" 2>/dev/null; then
    echo "Another bug-patrol instance is running. Exiting."
    exit 0
  fi
  trap 'rmdir "$LOCK_FILE.d" 2>/dev/null' EXIT
fi

if [ "$DRY_RUN" = true ]; then
  log "=== Bug Patrol DRY RUN started ==="
else
  log "=== Bug Patrol run started ==="
fi

log "Config: projects=$PROJECTS_FILE, max_errors=$MAX_ERRORS_PER_PROJECT"

bugsnag_get() {
  local endpoint="$1"
  local url="$BUGSNAG_API$endpoint"
  local response http_code

  response=$(curl -s -w "\n%{http_code}" --globoff \
    -H "Authorization: token $BUGSNAG_API_TOKEN" \
    -H "Content-Type: application/json" \
    "$url")

  http_code=$(echo "$response" | tail -1)
  response=$(echo "$response" | sed '$d')

  if [ "$http_code" != "200" ]; then
    log "ERROR: Bugsnag API returned HTTP $http_code for $endpoint"
    log "ERROR: Response: $response"
    echo ""
    return 1
  fi

  echo "$response"
}

# --- Process each project ---

project_count=0
PIDS=()
SESSIONS=()
declare -A PROMPTS

while IFS='|' read -r project_id repo_path base_branch; do
  # Skip comments and blank lines
  [[ "$project_id" =~ ^[[:space:]]*# ]] && continue
  [[ -z "$project_id" ]] && continue

  # Trim whitespace
  project_id=$(echo "$project_id" | xargs)
  repo_path=$(echo "$repo_path" | xargs)
  base_branch=$(echo "$base_branch" | xargs)

  project_count=$((project_count + 1))
  log "--- Project: $project_id ---"
  log "  Repo: $repo_path"
  log "  Base branch: $base_branch"

  if [ ! -d "$repo_path" ]; then
    log "WARN: Repo path $repo_path does not exist, skipping."
    continue
  fi

  SEEN_FILE="$STATE_DIR/${project_id}.seen"
  touch "$SEEN_FILE"
  seen_count=$(wc -l < "$SEEN_FILE" | xargs)
  log "  Previously seen errors: $seen_count"

  # Fetch recent open errors
  log "  Fetching open errors from Bugsnag..."
  errors_json=$(bugsnag_get "/projects/$project_id/errors?per_page=5&filters[error.status][]=open" || echo "")

  if [ -z "$errors_json" ] || [ "$errors_json" = "null" ]; then
    log "  Could not fetch errors (API error or empty response)."
    continue
  fi

  total_errors=$(echo "$errors_json" | jq -r 'length' 2>/dev/null || echo "0")
  log "  Fetched $total_errors errors from Bugsnag."

  error_ids=$(echo "$errors_json" | jq -r '[.[] | {id: .id, events: (.events // 0)}] | sort_by(-.events) | .[].id // empty' 2>/dev/null || echo "")

  if [ -z "$error_ids" ]; then
    log "  No open errors found."
    continue
  fi

  # Count how many are new vs seen
  new_count=0
  seen_skipped=0
  for eid in $error_ids; do
    if grep -qF "$eid" "$SEEN_FILE" 2>/dev/null; then
      seen_skipped=$((seen_skipped + 1))
    else
      new_count=$((new_count + 1))
    fi
  done
  log "  New: $new_count, Already seen: $seen_skipped"

  if [ "$new_count" -eq 0 ]; then
    log "  No new errors to process."
    continue
  fi

  processed=0

  for error_id in $error_ids; do
    if [ "$processed" -ge "$MAX_ERRORS_PER_PROJECT" ]; then
      log "  Hit max errors per project ($MAX_ERRORS_PER_PROJECT), moving on."
      break
    fi

    # Skip if already seen
    if grep -qF "$error_id" "$SEEN_FILE" 2>/dev/null; then
      continue
    fi

    # Extract error summary from the list response
    error_class=$(echo "$errors_json" | jq -r ".[] | select(.id == \"$error_id\") | .error_class // \"Unknown\"")
    message=$(echo "$errors_json" | jq -r ".[] | select(.id == \"$error_id\") | .message // \"No message\"")
    severity=$(echo "$errors_json" | jq -r ".[] | select(.id == \"$error_id\") | .severity // \"unknown\"")
    event_count=$(echo "$errors_json" | jq -r ".[] | select(.id == \"$error_id\") | .events // 0")
    short_id="${error_id:0:8}"

    log "  NEW ERROR: [$severity] $error_class - $message (occurrences: $event_count, id: $short_id)"

    # Fetch multiple event examples for richer diagnosis context
    log "  Fetching event examples for $short_id..."
    events_list=$(bugsnag_get "/projects/$project_id/errors/$error_id/events?per_page=5" || echo "")
    event_ids=$(echo "$events_list" | jq -r '.[].id // empty' 2>/dev/null || echo "")

    event_examples=""
    event_num=0
    if [ -n "$event_ids" ]; then
      for ev_id in $event_ids; do
        event_num=$((event_num + 1))
        full_event=$(bugsnag_get "/projects/$project_id/events/$ev_id" || echo "")

        if [ -z "$full_event" ] || [ "$full_event" = "null" ]; then
          continue
        fi

        # Extract stacktrace
        ev_stacktrace=$(echo "$full_event" | jq -r '
          .exceptions[0].stacktrace
          | map("\(.file):\(.lineNumber // "?") in \(.method // "unknown")")
          | .[0:15]
          | join("\n")
        ' 2>/dev/null || echo "Stack trace unavailable")

        # Extract request info
        ev_request=$(echo "$full_event" | jq -r '
          .request // {} |
          "URL: \(.url // "N/A")\nHTTP Method: \(.httpMethod // "N/A")"
        ' 2>/dev/null || echo "Request info unavailable")

        # Extract event details / metaData
        ev_metadata=$(echo "$full_event" | jq -r '
          .metaData // {} | to_entries
          | map("### \(.key)\n" + (.value | to_entries | map("  - \(.key): \(.value | tostring | .[0:200])") | join("\n")))
          | join("\n")
        ' 2>/dev/null || echo "No metadata")

        # Extract context (page/action that triggered the error)
        ev_context=$(echo "$full_event" | jq -r '.context // "N/A"' 2>/dev/null || echo "N/A")

        event_examples+="
---
### Event Example $event_num
**Context**: $ev_context

**Request**:
$ev_request

**Stack Trace**:
$ev_stacktrace

**Event Details (metaData)**:
$ev_metadata
"
      done
      log "  Fetched $event_num event example(s)."
    else
      log "  WARN: Could not find any events for error $short_id."
      event_examples="No event examples available."
    fi

    # Build the prompt
    PROMPT=$(cat <<PROMPT_EOF
You are investigating a production error reported by Bugsnag.

## Error Summary
- **Error Class**: $error_class
- **Message**: $message
- **Severity**: $severity
- **Total Occurrences**: $event_count
- **Bugsnag Error ID**: $error_id

## Event Examples ($event_num samples from production)
Look across all examples for patterns — different URLs, contexts, or metadata
may reveal whether this is one root cause or multiple triggers.
$event_examples

## Instructions
You are already on branch bugfix/bp-$short_id (based off $base_branch) in an isolated worktree.

1. Investigate the root cause in this codebase
2. Implement a fix
3. For backend changes: write or update tests to cover the fix where appropriate
4. Run the relevant tests to verify your fix (bundle exec rspec for the affected files)
5. Commit your changes with a clear message referencing the Bugsnag error
6. Push the branch and open a PR against '$base_branch'

## PR Requirements
- Follow the PR template in the repo if one exists (eg. .github/pull_request_template.md)
- Include **reproduction steps** so a reviewer can verify the fix manually:
  - What page/action triggers the error
  - What the user would see before the fix
  - What the user should see after the fix
  - For frontend/JS errors: include specific UI steps (click X, hover Y, paste into Z)

Keep the fix minimal and focused. If you cannot determine a fix with confidence,
create the PR as a draft explaining what you found and your best theory.
PROMPT_EOF
    )

    if [ "$DRY_RUN" = true ]; then
      log "[DRY RUN] Would launch Claude Code for: $error_class ($short_id)"
      log "[DRY RUN] Repo: $repo_path"
      log "[DRY RUN] Worktree: $repo_path/.bug-patrol-worktrees/bp-$short_id"
      log "[DRY RUN] Prompt:"
      echo "$PROMPT" | tee -a "$LOG_FILE"
      echo "" | tee -a "$LOG_FILE"
    else
      # Mark as seen BEFORE launching claude (prevents reprocessing on failure)
      echo "$error_id" >> "$SEEN_FILE"

      # Create worktree sequentially (avoid parallel disk I/O storms)
      worktree_dir="$SCRIPT_DIR/worktrees/bp-$short_id"
      branch_name="bugfix/bp-$short_id"

      log "  Creating worktree at $worktree_dir (branch: $branch_name)..."
      (
        cd "$repo_path"
        mkdir -p "$SCRIPT_DIR/worktrees"
        ionice -c3 nice -n 19 git worktree add "$worktree_dir" -b "$branch_name" "$base_branch" 2>&1
      ) || {
        log "  ERROR: Failed to create worktree for $short_id, skipping."
        processed=$((processed + 1))
        continue
      }

      # Queue session for parallel launch after all worktrees are ready
      SESSIONS+=("$worktree_dir|$repo_path|$short_id|$error_id")
      PROMPTS["$short_id"]="$PROMPT"

      log "  Worktree ready for: $error_class ($short_id)"
    fi

    processed=$((processed + 1))
  done

  log "  Prepared $processed errors for project $project_id."

done < "$PROJECTS_FILE"

# Launch all Claude sessions in parallel now that worktrees are created
if [ ${#SESSIONS[@]} -gt 0 ]; then
  log "Launching ${#SESSIONS[@]} Claude session(s) in parallel..."

  for session_info in "${SESSIONS[@]}"; do
    IFS='|' read -r worktree_dir repo_path short_id error_id <<< "$session_info"
    session_prompt="${PROMPTS[$short_id]}"

    log "  Starting session for $short_id in $worktree_dir"

    (
      cd "$worktree_dir"
      SESSION_LOG="$LOG_DIR/session-$short_id-$(date +%Y%m%d-%H%M%S).log"
      log "  Session log: $SESSION_LOG"
      ionice -c3 nice -n 19 claude -p "$session_prompt" --dangerously-skip-permissions 2>&1 | tee "$SESSION_LOG" >> "$LOG_FILE"
      exit_code=$?

      # Cleanup worktree after session
      cd "$repo_path"
      git worktree remove "$worktree_dir" --force 2>/dev/null || true

      if [ $exit_code -ne 0 ]; then
        log "  WARN: Claude session exited with non-zero status for $error_id"
      fi
      log "  Finished and cleaned up worktree for $short_id."
    ) &

    PIDS+=($!)
    log "  Spawned background process (PID: ${PIDS[-1]}) for $short_id."
  done

  log "Waiting for ${#PIDS[@]} session(s) to complete..."
  for pid in "${PIDS[@]}"; do
    wait "$pid" 2>/dev/null || true
  done
  log "All sessions complete."
fi

if [ "$project_count" -eq 0 ]; then
  log "WARNING: No projects configured in $PROJECTS_FILE"
  log "  Add a line like: bugsnag_project_id|/path/to/repo|base_branch"
fi

log "=== Bug Patrol run complete ($project_count projects) ==="
