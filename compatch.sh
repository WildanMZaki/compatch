#!/usr/bin/env bash

# =========================================================
# compatch - GitHub Commit Patcher
# =========================================================

set -euo pipefail
IFS=$'\n\t'

# =========================================================
# CONFIG
# =========================================================
TOKEN="${GITHUB_TOKEN:-}"
DRY_RUN=false
FORCE=false
STRIP_PREFIX=""
BASE_DIR="$(pwd)"
COMPATCH_DIR="${COMPATCH_DIR:-$HOME/.compatch}"
COMPATCH_RUN_DIR="${TMPDIR:-/tmp}/compatch/run_$$_${RANDOM}"
HISTORY_DIR="$COMPATCH_DIR/history"

# Colors
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

# Logging
log_info()    { echo -e "${BLUE}[INFO]${NC}    $*"; }
log_success() { echo -e "${GREEN}[OK]${NC}      $*"; }
log_warn()    { echo -e "${YELLOW}[WARN]${NC}    $*"; }
log_error()   { echo -e "${RED}[ERROR]${NC}   $*" >&2; }
log_dry()     { echo -e "${CYAN}[DRY RUN]${NC} $*"; }

# =========================================================
# INIT / CLEANUP
# =========================================================
cleanup() {
    if [[ -d "$COMPATCH_RUN_DIR" ]]; then
        rm -rf -- "$COMPATCH_RUN_DIR"
    fi
}
trap cleanup EXIT SIGINT SIGTERM

setup_run_env() {
    mkdir -p -- "$COMPATCH_RUN_DIR"
    mkdir -p -- "$COMPATCH_DIR/config"
    mkdir -p -- "$HISTORY_DIR"
}

# =========================================================
# UTILS
# =========================================================
safe_path() {
    local raw_path="$1"
    if [[ "$raw_path" == /* ]] || [[ "$raw_path" == *..* ]] || printf '%s' "$raw_path" | grep -qP '[\x00\n\r]'; then
        log_warn "Rejected unsafe path: $raw_path"
        return 1
    fi

    local resolved
    resolved="$(realpath -m "${BASE_DIR}/${raw_path}")"
    if [[ "$resolved" != "${BASE_DIR}"/* ]]; then
        log_warn "Rejected out-of-bounds path: $raw_path"
        return 1
    fi

    # Symlink check
    if [[ -L "$resolved" ]]; then
        local target
        target="$(readlink -f "$resolved")"
        if [[ "$target" != "${BASE_DIR}"/* ]]; then
            log_warn "Rejected symlink pointing out-of-bounds: $raw_path"
            return 1
        fi
    fi

    echo "$resolved"
}

calc_hash() {
    if command -v sha256sum &>/dev/null; then
        sha256sum "$1" | awk '{print $1}'
    elif command -v shasum &>/dev/null; then
        shasum -a 256 "$1" | awk '{print $1}'
    else
        echo "nohash"
    fi
}

check_token() {
    if [[ -z "$TOKEN" ]]; then
        log_error "GITHUB_TOKEN environment variable is not set."
        exit 1
    fi
}

github_api() {
    local endpoint="$1"
    local accept_header="${2:-application/vnd.github+json}"
    
    local resp_file="$COMPATCH_RUN_DIR/api_resp.json"
    local http_code
    http_code=$(curl -sL \
        --max-time 30 \
        -H "Authorization: token ${TOKEN}" \
        -H "Accept: ${accept_header}" \
        -H "X-GitHub-Api-Version: 2022-11-28" \
        -w "%{http_code}" \
        -o "$resp_file" \
        "https://api.github.com${endpoint}")
    
    if [[ "$http_code" -ge 400 ]]; then
        local msg
        msg=$(jq -re '.message // empty' "$resp_file" 2>/dev/null || echo "HTTP $http_code")
        log_error "GitHub API error: $msg"
        return 1
    fi
    cat "$resp_file"
}

# =========================================================
# CORE PATCH ENGINE
# =========================================================
apply_patch_engine() {
    local repo="$1"
    local target_ref="$2"
    local api_json="$3"
    
    local op_id
    op_id="$(date +%Y%m%d-%H%M%S)-$(head -c 4 /dev/urandom | xxd -p)"
    local backup_dir="$HISTORY_DIR/$op_id"
    local files_dir="$backup_dir/files"
    local manifest_file="$backup_dir/manifest.tsv"
    
    if [[ "$DRY_RUN" == false ]]; then
        mkdir -p -- "$files_dir"
        echo -e "meta\trepo=$repo,ref=$target_ref" > "$backup_dir/meta.txt"
    fi
    
    log_info "Operation ID: $op_id"
    
    local updated=0 removed=0 skipped=0 failed=0
    
    while IFS= read -r file_info; do
        local filename status
        filename=$(echo "$file_info" | jq -r '.filename')
        status=$(echo "$file_info" | jq -r '.status')
        
        local original_filename="$filename"
        if [[ -n "${STRIP_PREFIX:-}" ]]; then
            if [[ "$filename" == "$STRIP_PREFIX"* ]]; then
                filename="${filename#"$STRIP_PREFIX"}"
            else
                log_warn "File $original_filename does not match prefix '$STRIP_PREFIX', skipping."
                skipped=$((skipped + 1))
                continue
            fi
        fi
        
        echo ""
        if [[ "$original_filename" != "$filename" ]]; then
            log_info "File:   $original_filename -> $filename ($status)"
        else
            log_info "File:   $filename ($status)"
        fi
        
        local safe_file
        safe_file=$(safe_path "$filename") || {
            skipped=$((skipped + 1))
            continue
        }
        
        local orig_hash="nohash"
        # Backup existing file
        if [[ -f "$safe_file" ]]; then
            if [[ "$DRY_RUN" == false ]]; then
                mkdir -p -- "$(dirname "$files_dir/$filename")"
                cp -p -- "$safe_file" "$files_dir/$filename"
                orig_hash=$(calc_hash "$safe_file")
            fi
        fi
        
        if [[ "$DRY_RUN" == true ]]; then
            log_dry "Would $status: $filename"
            continue
        fi
        
        # Action handling
        if [[ "$status" == "removed" ]]; then
            if [[ -f "$safe_file" ]]; then
                rm -f -- "$safe_file"
                echo -e "DELETED\t$filename\t$orig_hash" >> "$manifest_file"
                log_success "Removed: $filename"
                removed=$((removed + 1))
            else
                log_warn "Already missing: $filename"
                skipped=$((skipped + 1))
            fi
            continue
        fi
        
        # Download new content
        local url_filename="${original_filename// /%20}"
        local contents_url="https://api.github.com/repos/${repo}/contents/${url_filename}?ref=${target_ref}"
        local temp_file="$COMPATCH_RUN_DIR/file_dl_tmp"
        local http_code
        http_code=$(curl -sL \
            --max-time 60 \
            -H "Authorization: token ${TOKEN}" \
            -H "Accept: application/vnd.github.raw+json" \
            -H "X-GitHub-Api-Version: 2022-11-28" \
            -w "%{http_code}" \
            -o "$temp_file" \
            "$contents_url") || true
            
        if [[ "$http_code" != "200" ]]; then
            log_error "Download failed (HTTP $http_code): $filename"
            rm -f -- "$temp_file"
            failed=$((failed + 1))
            continue
        fi
        
        mkdir -p -- "$(dirname "$safe_file")"
        cp -p -- "$temp_file" "$safe_file"
        rm -f -- "$temp_file"
        
        local new_hash
        new_hash=$(calc_hash "$safe_file")
        
        if [[ -f "$files_dir/$filename" ]]; then
            echo -e "MODIFIED\t$filename\t$new_hash" >> "$manifest_file"
        else
            echo -e "CREATED\t$filename\t$new_hash" >> "$manifest_file"
        fi
        
        log_success "Updated: $filename"
        updated=$((updated + 1))
        
    done < <(echo "$api_json" | jq -c '.files[]')
    
    echo ""
    log_success "Operation Complete. Updated: $updated, Removed: $removed, Skipped: $skipped, Failed: $failed"
    [[ "$DRY_RUN" == false ]] && log_info "Rollback ID: $op_id"
    [[ $failed -gt 0 ]] && exit 1
}

# =========================================================
# SUBCOMMANDS
# =========================================================

cmd_apply() {
    local repo="" commit=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --repo) repo="${2:-}"; shift 2 ;;
            --dry-run) DRY_RUN=true; shift ;;
            --force) FORCE=true; shift ;;
            --strip-prefix) STRIP_PREFIX="${2:-}"; shift 2 ;;
            -*) log_error "Unknown option: $1"; exit 1 ;;
            *) commit="$1"; shift ;;
        esac
    done
    
    [[ -z "$repo" || -z "$commit" ]] && { log_error "Usage: compatch apply <commit-sha> --repo owner/repo"; exit 1; }
    check_token
    
    log_info "Fetching commit $commit from $repo..."
    local api_response
    api_response=$(github_api "/repos/${repo}/commits/${commit}") || exit 1
    
    local files_count
    files_count=$(echo "$api_response" | jq '.files | length')
    [[ "$files_count" -eq 0 ]] && { log_warn "No files in commit."; exit 0; }
    
    apply_patch_engine "$repo" "$commit" "$api_response"
}

cmd_pr() {
    local repo="" pr=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --repo) repo="${2:-}"; shift 2 ;;
            --dry-run) DRY_RUN=true; shift ;;
            --force) FORCE=true; shift ;;
            --strip-prefix) STRIP_PREFIX="${2:-}"; shift 2 ;;
            -*) log_error "Unknown option: $1"; exit 1 ;;
            *) pr="$1"; shift ;;
        esac
    done
    
    [[ -z "$repo" || -z "$pr" ]] && { log_error "Usage: compatch pr <pr-number> --repo owner/repo"; exit 1; }
    check_token
    
    log_info "Fetching PR #$pr from $repo..."
    local pr_resp
    pr_resp=$(github_api "/repos/${repo}/pulls/${pr}") || exit 1
    
    local state
    state=$(echo "$pr_resp" | jq -r '.state')
    log_info "PR State: $state"
    if [[ "$state" != "open" ]] && [[ "$FORCE" == false ]]; then
        log_warn "PR is $state. Use --force to apply anyway."
        exit 1
    fi
    
    local pr_head_sha
    pr_head_sha=$(echo "$pr_resp" | jq -r '.head.sha')
    
    log_info "Fetching PR files..."
    local files_resp
    files_resp=$(github_api "/repos/${repo}/pulls/${pr}/files") || exit 1
    
    local files_count
    files_count=$(echo "$files_resp" | jq 'length')
    [[ "$files_count" -eq 0 ]] && { log_warn "No files in PR."; exit 0; }
    
    local api_json
    api_json=$(jq -n --argjson f "$files_resp" '{files: $f}')
    
    apply_patch_engine "$repo" "$pr_head_sha" "$api_json"
}

cmd_compare() {
    local repo="" base="" head=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --repo) repo="${2:-}"; shift 2 ;;
            --dry-run) DRY_RUN=true; shift ;;
            --force) FORCE=true; shift ;;
            --strip-prefix) STRIP_PREFIX="${2:-}"; shift 2 ;;
            -*) log_error "Unknown option: $1"; exit 1 ;;
            *) 
                if [[ -z "$base" ]]; then base="$1"
                elif [[ -z "$head" ]]; then head="$1"
                fi
                shift ;;
        esac
    done
    
    [[ -z "$repo" || -z "$base" || -z "$head" ]] && { log_error "Usage: compatch compare <base> <head> --repo owner/repo"; exit 1; }
    check_token
    
    log_info "Fetching comparison ${base}...${head} from $repo..."
    local api_response
    api_response=$(github_api "/repos/${repo}/compare/${base}...${head}") || exit 1
    
    local files_count
    files_count=$(echo "$api_response" | jq '.files | length')
    [[ "$files_count" -eq 0 ]] && { log_warn "No files in comparison."; exit 0; }
    
    local target_ref
    target_ref=$(echo "$api_response" | jq -r '.commits[-1].sha // empty')
    [[ -z "$target_ref" ]] && target_ref="$head"
    
    apply_patch_engine "$repo" "$target_ref" "$api_response"
}

cmd_rollback() {
    local op_id=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --dry-run) DRY_RUN=true; shift ;;
            --force) FORCE=true; shift ;;
            -*) log_error "Unknown option: $1"; exit 1 ;;
            *) op_id="$1"; shift ;;
        esac
    done
    
    [[ -z "$op_id" ]] && { log_error "Usage: compatch rollback <op-id>"; exit 1; }
    
    local backup_dir="$HISTORY_DIR/$op_id"
    [[ ! -d "$backup_dir" ]] && { log_error "Operation ID not found: $op_id"; exit 1; }
    
    local manifest_file="$backup_dir/manifest.tsv"
    [[ ! -f "$manifest_file" ]] && { log_error "Manifest not found for $op_id"; exit 1; }
    
    log_info "Rolling back operation: $op_id"
    
    local restored=0 deleted=0 skipped=0
    
    while IFS=$'\t' read -r action filename target_hash; do
        [[ -z "$action" ]] && continue
        
        local safe_file
        safe_file=$(safe_path "$filename") || continue
        
        # Check drift
        if [[ "$action" == "MODIFIED" || "$action" == "CREATED" ]]; then
            if [[ -f "$safe_file" ]]; then
                local current_hash
                current_hash=$(calc_hash "$safe_file")
                if [[ "$current_hash" != "$target_hash" && "$FORCE" == false ]]; then
                    log_warn "File drifted (hash mismatch): $filename. Use --force to overwrite."
                    skipped=$((skipped + 1))
                    continue
                fi
            fi
        fi
        
        if [[ "$DRY_RUN" == true ]]; then
            log_dry "Would rollback $action for: $filename"
            continue
        fi
        
        if [[ "$action" == "MODIFIED" || "$action" == "DELETED" ]]; then
            local backup_file="$backup_dir/files/$filename"
            if [[ -f "$backup_file" ]]; then
                mkdir -p -- "$(dirname "$safe_file")"
                cp -p -- "$backup_file" "$safe_file"
                log_success "Restored: $filename"
                restored=$((restored + 1))
            else
                log_error "Backup missing for: $filename"
                skipped=$((skipped + 1))
            fi
        elif [[ "$action" == "CREATED" ]]; then
            if [[ -f "$safe_file" ]]; then
                rm -f -- "$safe_file"
                log_success "Deleted: $filename"
                deleted=$((deleted + 1))
            fi
        fi
        
    done < "$manifest_file"
    
    log_success "Rollback complete. Restored: $restored, Deleted: $deleted, Skipped: $skipped"
}

cmd_history() {
    log_info "Operation History:"
    if [[ ! -d "$HISTORY_DIR" ]]; then
        echo "No history found."
        exit 0
    fi
    for dir in "$HISTORY_DIR"/*; do
        [[ -d "$dir" ]] || continue
        local op_id
        op_id=$(basename "$dir")
        local meta=""
        [[ -f "$dir/meta.txt" ]] && meta=$(cat "$dir/meta.txt")
        echo -e "${CYAN}${op_id}${NC}\t${meta}"
    done
}

cmd_cleanup() {
    local keep=7
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --keep) keep="${2:-}"; shift 2 ;;
            -*) log_error "Unknown option: $1"; exit 1 ;;
        esac
    done
    
    log_info "Cleaning up operations older than $keep days..."
    if [[ -d "$HISTORY_DIR" ]]; then
        if [[ "$OSTYPE" == "darwin"* ]]; then
            find "$HISTORY_DIR" -mindepth 1 -maxdepth 1 -type d -mtime +"$keep" -exec rm -rf {} +
        else
            find "$HISTORY_DIR" -mindepth 1 -maxdepth 1 -type d -mtime +"$keep" -exec rm -rf {} +
        fi
        log_success "Cleanup complete."
    fi
}

cmd_help() {
    cat <<EOF

compatch - GitHub Commit Patcher

Usage:
  export GITHUB_TOKEN="ghp_xxx"
  
  compatch apply <commit-sha> --repo owner/repo [--dry-run] [--force] [--strip-prefix <prefix>]
  compatch pr <pr-number> --repo owner/repo [--dry-run] [--force] [--strip-prefix <prefix>]
  compatch compare <base> <head> --repo owner/repo [--dry-run] [--force] [--strip-prefix <prefix>]
  compatch rollback <op-id> [--dry-run] [--force]
  compatch history
  compatch cleanup [--keep <days>]

Options:
  --repo           GitHub repository in owner/repo format
  --dry-run        Preview changes without applying them
  --force          Bypass safety checks (PR open state, drift hash check)
  --strip-prefix   Remove the specified prefix from file paths (e.g., 'app/')
  --help           Show this help message

Environment:
  GITHUB_TOKEN  GitHub Personal Access Token (required for GitHub API)
  COMPATCH_DIR  Directory for persistent backups (default: ~/.compatch)

EOF
}

# =========================================================
# MAIN DISPATCHER
# =========================================================

setup_run_env

if [[ $# -eq 0 ]]; then
    cmd_help
    exit 1
fi

SUBCOMMAND="$1"
shift

case "$SUBCOMMAND" in
    apply) cmd_apply "$@" ;;
    pr) cmd_pr "$@" ;;
    compare) cmd_compare "$@" ;;
    rollback) cmd_rollback "$@" ;;
    history) cmd_history "$@" ;;
    cleanup) cmd_cleanup "$@" ;;
    help|--help|-h) cmd_help ;;
    *) log_error "Unknown command: $SUBCOMMAND"; cmd_help; exit 1 ;;
esac

exit 0