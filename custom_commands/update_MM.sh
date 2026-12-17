#!/bin/bash
set -o pipefail

# ============================================================================
# MagicMirror Update Script with Logging
# ============================================================================
# Robust update script for MagicMirror and all modules with comprehensive logging
# Suitable for running from Home Assistant, crontab, or manual execution
# ============================================================================

# Configuration
DEFAULT_MM_DIR="${HOME}/MagicMirror"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE="${MM_UPDATE_LOG_FILE:-${SCRIPT_DIR}/update_MM.log}"
LOCK_FILE="${MM_UPDATE_LOCK_FILE:-/tmp/magicmirror_update.lock}"
PM2_PROCESS_NAME="${MM_UPDATE_PM2_PROCESS_NAME:-${PM2_PROCESS_NAME:-mm}}"
UPDATE_MODE="install"
LOCK_OWNED=0
LOCK_FAILURE_REASON=""
UPDATE_FAILED=0
INSTALLED_VERSION=""
LATEST_VERSION=""
declare -a REPOSITORIES=()
declare -a AVAILABLE_UPDATE_NAMES=()

# Colors for console output (disabled if not a TTY)
if [ -t 1 ]; then
  RED='\033[0;31m'
  GREEN='\033[0;32m'
  YELLOW='\033[1;33m'
  BLUE='\033[0;34m'
  NC='\033[0m' # No Color
else
  RED=''
  GREEN=''
  YELLOW=''
  BLUE=''
  NC=''
fi

# Tracking variables
UPDATES_MADE=0
MODULES_UPDATED=0
MODULES_SKIPPED=0
MODULES_FAILED=0
START_TIME=$(date +%s)

# ============================================================================
# Logging Functions
# ============================================================================

# Keep the active log and two previous runs.
rotate_logs() {
  if [ -f "${LOG_FILE}.1" ] && ! mv -f "${LOG_FILE}.1" "${LOG_FILE}.2"; then
    printf '[%s] Failed to rotate log file %s.1\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$LOG_FILE" >&2
    return 1
  fi

  if [ -f "$LOG_FILE" ] && ! mv -f "$LOG_FILE" "${LOG_FILE}.1"; then
    printf '[%s] Failed to rotate log file %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$LOG_FILE" >&2
    return 1
  fi
}

log_stderr() {
  printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" >&2
}

# Simplified log with timestamp to file and console
log_msg() {
  local level="$1"
  local msg="$2"
  [ "$UPDATE_MODE" = "check" ] && return 0

  local timestamp="$(date '+%Y-%m-%d %H:%M:%S')"
  local formatted="[$timestamp] $msg"
  
  case $level in
    info)   echo -e "${BLUE}${formatted}${NC}" >&2 ;;
    ok)     echo -e "${GREEN}${formatted}${NC}" >&2 ;;
    warn)   echo -e "${YELLOW}${formatted}${NC}" >&2 ;;
    err)    echo -e "${RED}${formatted}${NC}" >&2 ;;
    *)      echo "${formatted}" >&2 ;;
  esac
  
  echo "$formatted" >> "$LOG_FILE" 2>/dev/null || true
}

log_info() { log_msg info "$1"; }
log_success() { log_msg ok "$1"; }
log_warn() { log_msg warn "$1"; }
log_error() { log_msg err "$1"; }

# ============================================================================
# Utility Functions
# ============================================================================

# Check if a command exists
command_exists() {
  command -v "$1" >/dev/null 2>&1
}

# Check lock file to prevent concurrent runs
check_lock() {
  local lock_pid
  LOCK_FAILURE_REASON=""
  if ( set -o noclobber; printf '%s\n' "$$" > "$LOCK_FILE" ) 2>/dev/null; then
    LOCK_OWNED=1
    return 0
  fi

  lock_pid=$(cat "$LOCK_FILE" 2>/dev/null || true)
  if [[ "$lock_pid" =~ ^[0-9]+$ ]] && kill -0 "$lock_pid" 2>/dev/null; then
    LOCK_FAILURE_REASON="Another update process is already running (PID: $lock_pid)"
    return 1
  fi

  rm -f "$LOCK_FILE"
  if ( set -o noclobber; printf '%s\n' "$$" > "$LOCK_FILE" ) 2>/dev/null; then
    LOCK_OWNED=1
    return 0
  fi

  LOCK_FAILURE_REASON="Could not acquire update lock"
  return 1
}

# Clean up lock file and temp resources
cleanup() {
  if [ "$LOCK_OWNED" -eq 1 ]; then
    if [ "$(cat "$LOCK_FILE" 2>/dev/null)" = "$$" ]; then
      rm -f "$LOCK_FILE"
    fi
    log_info "Cleanup complete"
  fi
}

# Trap errors and cleanup
trap cleanup EXIT

publish_update_status() {
  local status="$1"
  local message="$2"
  local progress="${3:-}"
  local in_progress="${4:-false}"

  log_info "Update status: $status - $message"

  if [ -z "${MM_UPDATE_MQTT_SERVER:-}" ] || [ -z "${MM_UPDATE_STATE_TOPIC:-}" ]; then
    log_info "MQTT update state not configured; reporting to log only"
    return 0
  fi

  if [ -z "$INSTALLED_VERSION" ] || [ -z "$LATEST_VERSION" ]; then
    if [ "$UPDATE_MODE" = "install" ] && [ "$status" = "failed" ]; then
      INSTALLED_VERSION="Installed"
      LATEST_VERSION="Update available"
    else
      log_info "Leaving MQTT update state unchanged because repository versions are unavailable"
      return 0
    fi
  fi

  if ! node "$SCRIPT_DIR/publish_update_status.js" \
    "$INSTALLED_VERSION" "$LATEST_VERSION" "$in_progress" "$progress" "$message"; then
    log_error "Failed to publish update state: $status"
  fi
}

trap 'log_error "Script interrupted"; publish_update_status "failed" "Update process was interrupted"; exit 130' INT TERM

# ============================================================================
# Validation Functions
# ============================================================================

# Validate required commands
check_requirements() {
  local missing_cmds=()
  
  local required_cmds=(git node sha256sum)
  [ "$UPDATE_MODE" = "install" ] && required_cmds+=(npm)

  for cmd in "${required_cmds[@]}"; do
    if ! command_exists "$cmd"; then
      missing_cmds+=("$cmd")
    fi
  done
  
  if [ ${#missing_cmds[@]} -gt 0 ]; then
    log_error "Missing required commands: ${missing_cmds[*]}"
    return 1
  fi

  return 0
}

# Validate MagicMirror directory
validate_directories() {
  local mm_dir="${1:-$DEFAULT_MM_DIR}"
  local modules_dir="$mm_dir/modules"
  
  if [ ! -d "$mm_dir" ]; then
    log_error "MagicMirror directory not found: $mm_dir"
    return 1
  fi
  
  if [ ! -d "$modules_dir" ]; then
    log_error "Modules directory not found: $modules_dir"
    return 1
  fi
  
  if [ ! -e "$mm_dir/.git" ]; then
    log_error "MagicMirror is not a git repository: $mm_dir"
    return 1
  fi
  
  echo "$mm_dir"
}

collect_repositories() {
  local mm_dir="$1"
  local modules_dir="$mm_dir/modules"
  local module

  REPOSITORIES=("$mm_dir")
  while IFS= read -r -d '' module; do
    [ -e "$module/.git" ] && REPOSITORIES+=("$module")
  done < <(find "$modules_dir" -maxdepth 1 -type d -name "MMM-*" -print0)
}

get_upstream_ref() {
  git -C "$1" rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null
}

fetch_repositories() {
  local repo
  local failed=0
  local upstream

  for repo in "${REPOSITORIES[@]}"; do
    upstream=$(get_upstream_ref "$repo") || {
      if [ "$repo" = "${REPOSITORIES[0]}" ]; then
        log_error "No upstream branch is configured for MagicMirror"
        failed=1
      else
        log_warn "Skipping $(basename "$repo") (no upstream branch configured)"
      fi
      continue
    }

    if ! git -C "$repo" fetch --quiet; then
      log_error "Failed to fetch $(basename "$repo")"
      failed=1
    fi
  done

  return "$failed"
}

aggregate_version() {
  local version_kind="$1"
  local repo
  local head
  local upstream
  local ahead
  local ref

  for repo in "${REPOSITORIES[@]}"; do
    head=$(git -C "$repo" rev-parse HEAD) || return 1
    ref="$head"
    upstream=$(get_upstream_ref "$repo") || upstream=""

    if [ "$version_kind" = "latest" ] && [ -n "$upstream" ]; then
      ahead=$(git -C "$repo" rev-list --count "HEAD..$upstream") || return 1
      if [ "$ahead" -gt 0 ]; then
        ref=$(git -C "$repo" rev-parse "$upstream") || return 1
      fi
    fi

    printf '%s:%s\n' "$(basename "$repo")" "$ref"
  done | sha256sum | awk '{ print $1 }'
}

collect_available_update_names() {
  local repo
  local upstream
  local ahead

  AVAILABLE_UPDATE_NAMES=()
  for repo in "${REPOSITORIES[@]}"; do
    upstream=$(get_upstream_ref "$repo") || continue
    ahead=$(git -C "$repo" rev-list --count "HEAD..$upstream") || return 1
    [ "$ahead" -gt 0 ] || continue

    if [ "$repo" = "${REPOSITORIES[0]}" ]; then
      AVAILABLE_UPDATE_NAMES+=("MagicMirror")
    else
      AVAILABLE_UPDATE_NAMES+=("$(basename "$repo")")
    fi
  done
}

format_available_update_summary() {
  local name
  local summary=""

  for name in "${AVAILABLE_UPDATE_NAMES[@]}"; do
    [ -n "$summary" ] && summary+=", "
    summary+="$name"
  done

  if [ -n "$summary" ]; then
    printf 'Updates available: %s' "$summary"
  else
    printf 'Updates are available for MagicMirror or tracked modules'
  fi
}

calculate_update_versions() {
  local installed_fingerprint
  local latest_fingerprint

  installed_fingerprint=$(aggregate_version installed) || {
    log_error "Failed to determine installed repository versions"
    return 1
  }
  latest_fingerprint=$(aggregate_version latest) || {
    log_error "Failed to determine upstream repository versions"
    return 1
  }

  INSTALLED_VERSION="Up to date"
  if [ "$installed_fingerprint" = "$latest_fingerprint" ]; then
    LATEST_VERSION="$INSTALLED_VERSION"
    AVAILABLE_UPDATE_NAMES=()
  else
    INSTALLED_VERSION="Installed"
    LATEST_VERSION="Update available"
    collect_available_update_names || {
      log_error "Failed to determine which repositories have updates"
      return 1
    }
  fi
}

check_for_updates() {
  local mm_dir="$1"
  local message
  local fetch_failed=0

  collect_repositories "$mm_dir"
  fetch_repositories || fetch_failed=1

  if ! calculate_update_versions; then
    publish_update_status "check_failed" "Could not determine repository versions"
    return 1
  fi

  if [ "$fetch_failed" -eq 1 ]; then
    if [ "$INSTALLED_VERSION" = "$LATEST_VERSION" ]; then
      INSTALLED_VERSION=""
      LATEST_VERSION=""
      message="Could not check upstream refs; the previous update result is unchanged"
    else
      message="Could not check all upstream refs; $(format_available_update_summary)"
    fi
    publish_update_status "check_failed" "$message"
    return 1
  fi

  if [ "$INSTALLED_VERSION" = "$LATEST_VERSION" ]; then
    message="MagicMirror and tracked modules are up to date"
    publish_update_status "up_to_date" "$message"
  else
    message=$(format_available_update_summary)
    if [ "$UPDATE_MODE" = "install" ]; then
      publish_update_status "available" "$message" 0 true
    else
      publish_update_status "available" "$message"
    fi
  fi
}

# ============================================================================
# Update Functions
# ============================================================================

# Update MagicMirror base repository
update_base() {
  local mm_dir="$1"
  local head_before
  local head_after
  
  log_info "Updating MagicMirror base directory..."
  
  cd "$mm_dir" || return 1
  head_before=$(git rev-parse HEAD) || return 1
  
  # Fetch latest changes without pulling
  if ! git fetch --quiet; then
    log_error "Failed to fetch updates from git"
    return 1
  fi
  
  # Pull latest changes
  if ! git pull --ff-only; then
    log_error "Failed to pull updates from git"
    return 1
  fi

  head_after=$(git rev-parse HEAD) || return 1
  if [ "$head_before" = "$head_after" ]; then
    log_info "Base directory is already up to date"
    return 0
  fi
  
  log_info "New changes found for base directory"
  
  # Run npm install for base
  if npm run install-mm 2>&1 | tee -a "$LOG_FILE" >/dev/null; then
    log_success "Successfully installed base dependencies"
    UPDATES_MADE=1
    return 0
  else
    log_error "Failed to run npm install-mm"
    return 1
  fi
}

# Update a single module
update_module() {
  local module_path="$1"
  local module_name
  local head_before
  local head_after
  local upstream
  module_name=$(basename "$module_path")
  
  # Skip non-git modules
  if [ ! -e "$module_path/.git" ]; then
    log_warn "Skipping $module_name (not a git repository)"
    ((MODULES_SKIPPED++))
    return 0
  fi
  
  log_info "Updating $module_name..."
  
  cd "$module_path" || return 1
  head_before=$(git rev-parse HEAD) || {
    log_error "Failed to determine current revision for $module_name"
    ((MODULES_FAILED++))
    return 1
  }
  upstream=$(get_upstream_ref "$module_path") || {
    log_warn "Skipping $module_name (no upstream branch configured)"
    ((MODULES_SKIPPED++))
    return 0
  }
  
  # Fetch latest changes without pulling
  if ! git fetch --quiet; then
    log_error "Failed to fetch $module_name"
    ((MODULES_FAILED++))
    return 1
  fi

  if ! git pull --ff-only; then
    log_error "Failed to pull $module_name"
    ((MODULES_FAILED++))
    return 1
  fi
  
  head_after=$(git rev-parse HEAD) || {
    log_error "Failed to determine updated revision for $module_name"
    ((MODULES_FAILED++))
    return 1
  }
  if [ "$head_before" = "$head_after" ]; then
    log_info "$module_name is already up to date"
    ((MODULES_SKIPPED++))
    return 0
  fi
  
  log_info "New changes found for $module_name"
  
  # Install dependencies if package.json exists
  if [ -f "package.json" ]; then
    if npm install 2>&1 | tee -a "$LOG_FILE" >/dev/null; then
      log_success "Successfully updated $module_name"
      ((MODULES_UPDATED++))
      UPDATES_MADE=1
      return 0
    else
      log_error "Failed to install dependencies for $module_name"
      ((MODULES_FAILED++))
      return 1
    fi
  else
    log_success "Updated $module_name (no npm dependencies)"
    ((MODULES_UPDATED++))
    UPDATES_MADE=1
    return 0
  fi
}

# Update all modules
update_modules() {
  local modules_dir="$1"
  local module_count=0
  local updated_count=0
  local module
  local progress
  local -a modules=()
  
  log_info "Finding modules in $modules_dir..."
  
  # Find all MMM-* directories
  while IFS= read -r -d '' module; do
    modules+=("$module")
  done < <(find "$modules_dir" -maxdepth 1 -type d -name "MMM-*" -print0)

  module_count=${#modules[@]}
  for module in "${modules[@]}"; do
    update_module "$module" || UPDATE_FAILED=1
    ((updated_count++))
    if [ "$module_count" -gt 0 ]; then
      progress=$((30 + updated_count * 60 / module_count))
      publish_update_status "installing" "Updating $(basename "$module")" "$progress" true
    fi
  done
  
  log_info "Module update complete ($module_count modules found)"
}

# Restart MagicMirror via PM2
restart_magicmirror() {
  if ! command_exists pm2; then
    log_error "pm2 not available - cannot restart MagicMirror"
    return 1
  fi
  
  log_info "Restarting MagicMirror process: $PM2_PROCESS_NAME..."
  
  if pm2 restart "$PM2_PROCESS_NAME" >/dev/null 2>&1; then
    log_success "MagicMirror restarted successfully"
    return 0
  else
    log_error "Failed to restart MagicMirror"
    return 1
  fi
}

# ============================================================================
# Main Execution
# ============================================================================

main() {
  local requested_dir=""
  local arg
  local magicmirror_dir
  local end_time
  local duration

  for arg in "$@"; do
    case "$arg" in
      --check) UPDATE_MODE="check" ;;
      --install) UPDATE_MODE="install" ;;
      *)
        if [ -z "$requested_dir" ]; then
          requested_dir="$arg"
        else
          log_stderr "Unexpected argument: $arg"
          return 2
        fi
        ;;
    esac
  done

  if ! check_lock; then
    if [ "$UPDATE_MODE" = "check" ]; then
      return 0
    fi
    log_stderr "$LOCK_FAILURE_REASON"
    if [ "$LOCK_FAILURE_REASON" = "Could not acquire update lock" ]; then
      publish_update_status "failed" "Could not acquire update lock"
    fi
    return 1
  fi

  if [ "$UPDATE_MODE" = "install" ]; then
    if ! rotate_logs; then
      publish_update_status "failed" "Could not rotate update logs"
      return 1
    fi
  fi

  log_info "=========================================="
  log_info "MagicMirror Update Script"
  log_info "=========================================="
  log_info "Log file: $LOG_FILE"

  if ! check_requirements; then
    publish_update_status "failed" "Required commands are missing"
    return 1
  fi
  
  magicmirror_dir=$(validate_directories "${requested_dir:-$DEFAULT_MM_DIR}") || {
    publish_update_status "failed" "MagicMirror directory validation failed"
    return 1
  }
  
  log_info "MagicMirror directory: $magicmirror_dir"

  if [ "$UPDATE_MODE" = "check" ]; then
    check_for_updates "$magicmirror_dir"
    return $?
  fi

  if ! check_for_updates "$magicmirror_dir"; then
    publish_update_status "failed" "Could not check upstream refs; update was not started"
    return 1
  fi

  if [ "$INSTALLED_VERSION" = "$LATEST_VERSION" ]; then
    publish_update_status "up_to_date" "MagicMirror and tracked modules are already up to date"
    return 0
  fi

  publish_update_status "installing" "Starting MagicMirror and module updates" 0 true
  publish_update_status "installing" "Updating MagicMirror core" 10 true
  update_base "$magicmirror_dir" || UPDATE_FAILED=1
  publish_update_status "installing" "MagicMirror core update finished" 30 true
  update_modules "$magicmirror_dir/modules"

  if [ $UPDATES_MADE -eq 1 ]; then
    publish_update_status "restarting" "Restarting MagicMirror with PM2" 95 true
    restart_magicmirror || UPDATE_FAILED=1
  fi
  
  calculate_update_versions || UPDATE_FAILED=1
  end_time=$(date +%s)
  duration=$((end_time - START_TIME))
  
  log_info "=========================================="
  log_info "Duration: ${duration}s"
  log_info "Modules updated: $MODULES_UPDATED"
  log_info "Modules skipped: $MODULES_SKIPPED"
  log_info "Modules failed: $MODULES_FAILED"
  log_info "=========================================="

  if [ "$UPDATE_FAILED" -eq 0 ]; then
    log_success "Update process completed successfully"
    publish_update_status "success" "MagicMirror and tracked modules updated successfully" 100 false
    return 0
  fi

  log_error "Update process completed with failures"
  publish_update_status "failed" "One or more update or restart steps failed"
  return 1
}

# Run main function
main "$@"
exit $?

