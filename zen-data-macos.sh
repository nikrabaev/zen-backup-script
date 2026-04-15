#!/bin/bash

set -euo pipefail

readonly SCRIPT_NAME="$(basename "$0")"
readonly BACKUP_ROOT="${ZEN_BACKUP_ROOT:-$HOME/Backups/ZenBrowser}"
readonly ARCHIVE_PREFIX="zen_data_backup"
readonly STAGED_DIR_NAME="zen-data"
readonly METADATA_FILE_NAME="BACKUP-METADATA.txt"
readonly ARCHIVE_FORMAT="zen-data-macos-v1"

log() {
    printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

die() {
    log "ERROR: $*" >&2
    exit 1
}

usage() {
    cat <<EOF
Usage:
  $SCRIPT_NAME backup
  $SCRIPT_NAME restore [archive.tar.gz]
  $SCRIPT_NAME --help

Backs up or restores the full Zen Browser macOS data directory.

Detected macOS data paths (checked in this order):
  1. ~/Library/Application Support/zen
  2. ~/Library/Application Support/Zen
  3. ~/Library/Application Support/Zen Browser

Backups are stored in:
  $BACKUP_ROOT

Notes:
  - Close Zen before backup or restore for the safest result.
  - Restore replaces the detected Zen data directory in place.
  - Before restore, the current data directory is preserved as a
    timestamped rollback copy next to the live directory.
EOF
}

candidate_data_roots() {
    printf '%s\n' \
        "$HOME/Library/Application Support/zen" \
        "$HOME/Library/Application Support/Zen" \
        "$HOME/Library/Application Support/Zen Browser"
}

checked_paths_text() {
    while IFS= read -r path; do
        printf '  - %s\n' "$path"
    done < <(candidate_data_roots)
}

detect_data_root() {
    local path
    while IFS= read -r path; do
        if [ -d "$path" ]; then
            printf '%s\n' "$path"
            return 0
        fi
    done < <(candidate_data_roots)

    die "Zen data directory not found. Checked:
$(checked_paths_text)"
}

is_zen_running() {
    pgrep -x "Zen" >/dev/null 2>&1 \
        || pgrep -if "Zen Browser" >/dev/null 2>&1 \
        || pgrep -x "zen" >/dev/null 2>&1
}

confirm() {
    local prompt="$1"
    local answer
    read -r -p "$prompt [y/N] " answer
    [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]
}

timestamp() {
    date '+%Y-%m-%d_%H-%M-%S'
}

human_size() {
    local path="$1"
    du -sh "$path" 2>/dev/null | awk '{print $1}'
}

cleanup_dir() {
    local dir="${1:-}"
    if [ -n "$dir" ] && [ -d "$dir" ]; then
        rm -rf "$dir"
    fi
}

remove_lock_files() {
    local root="$1"
    log "Removing transient lock files under $root"
    find "$root" \
        \( -name ".parentlock" -o -name "parent.lock" -o -name "lock" -o -name "lock-*" \) \
        -print -exec rm -rf {} + 2>/dev/null || true
}

write_metadata() {
    local metadata_path="$1"
    local source_root="$2"

    cat > "$metadata_path" <<EOF
format=$ARCHIVE_FORMAT
created_at=$(date '+%Y-%m-%dT%H:%M:%S%z')
source_root=$source_root
hostname=$(hostname)
EOF
}

select_archive() {
    local archives=()
    local archive
    local choice

    if [ -d "$BACKUP_ROOT" ]; then
        while IFS= read -r archive; do
            archives+=("$archive")
        done < <(find "$BACKUP_ROOT" -maxdepth 1 -type f -name "${ARCHIVE_PREFIX}_*.tar.gz" | sort -r)
    fi

    [ "${#archives[@]}" -gt 0 ] || die "No backup archives found in $BACKUP_ROOT"

    if [ "${#archives[@]}" -eq 1 ]; then
        printf '%s\n' "${archives[0]}"
        return 0
    fi

    log "Found ${#archives[@]} backup archive(s) in $BACKUP_ROOT"
    printf 'Select archive:\n'
    for i in "${!archives[@]}"; do
        printf '  [%d] %s\n' "$((i + 1))" "$(basename "${archives[$i]}")"
    done

    read -r -p "> " choice
    choice="${choice:-1}"

    [[ "$choice" =~ ^[0-9]+$ ]] || die "Invalid archive selection: $choice"
    archive="${archives[$((choice - 1))]:-}"
    [ -n "$archive" ] || die "Archive selection out of range: $choice"
    printf '%s\n' "$archive"
}

validate_archive_contents() {
    local extracted_root="$1"
    local staged_root="$extracted_root/$STAGED_DIR_NAME"
    local metadata_path="$extracted_root/$METADATA_FILE_NAME"

    [ -d "$staged_root" ] || die "Archive is missing expected directory: $STAGED_DIR_NAME"
    [ -f "$metadata_path" ] || die "Archive is missing metadata file: $METADATA_FILE_NAME"
    grep -q "^format=$ARCHIVE_FORMAT$" "$metadata_path" || die "Archive metadata format is not supported"
}

backup_command() {
    local source_root
    local source_size
    local temp_dir=""
    local staged_root
    local archive_path
    local archive_name
    local created_at

    source_root="$(detect_data_root)"
    source_size="$(human_size "$source_root")"

    if is_zen_running; then
        log "Zen appears to be running."
        log "A closed browser is safer for a consistent backup."
        confirm "Continue with backup anyway?" || die "Backup cancelled because Zen is running"
    fi

    mkdir -p "$BACKUP_ROOT"

    temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/zen_data_backup.XXXXXX")"
    trap 'cleanup_dir "${temp_dir:-}"' EXIT

    staged_root="$temp_dir/$STAGED_DIR_NAME"
    archive_name="${ARCHIVE_PREFIX}_$(timestamp).tar.gz"
    archive_path="$BACKUP_ROOT/$archive_name"
    created_at="$(date '+%Y-%m-%d %H:%M:%S')"

    log "Starting backup"
    log "Source root: $source_root"
    log "Source size: $source_size"
    log "Copying data into staging area: $staged_root"
    ditto -V "$source_root" "$staged_root"

    remove_lock_files "$staged_root"

    log "Writing metadata file"
    write_metadata "$temp_dir/$METADATA_FILE_NAME" "$source_root"

    log "Creating archive: $archive_path"
    COPYFILE_DISABLE=1 tar -czvf "$archive_path" -C "$temp_dir" "$STAGED_DIR_NAME" "$METADATA_FILE_NAME"

    log "Backup completed"
    log "Created at: $created_at"
    log "Archive path: $archive_path"
    log "Archive size: $(human_size "$archive_path")"
}

restore_command() {
    local archive_path="${1:-}"
    local target_root
    local temp_dir=""
    local staged_root
    local rollback_root
    local target_parent
    local target_name

    target_root="$(detect_data_root)"

    if [ -z "$archive_path" ]; then
        archive_path="$(select_archive)"
    fi

    [ -f "$archive_path" ] || die "Backup archive not found: $archive_path"
    [ -r "$archive_path" ] || die "Backup archive is not readable: $archive_path"

    if is_zen_running; then
        log "Zen appears to be running."
        log "Restore is safest with Zen fully closed."
        confirm "Continue with restore anyway?" || die "Restore cancelled because Zen is running"
    fi

    log "Restore archive: $archive_path"
    log "Target root: $target_root"
    log "Archive size: $(human_size "$archive_path")"
    confirm "Restore will replace the current Zen data directory. Continue?" || die "Restore cancelled"

    temp_dir="$(mktemp -d "${TMPDIR:-/tmp}/zen_data_restore.XXXXXX")"
    trap 'cleanup_dir "${temp_dir:-}"' EXIT

    log "Extracting archive into temporary directory: $temp_dir"
    tar -xzvf "$archive_path" -C "$temp_dir"

    validate_archive_contents "$temp_dir"
    staged_root="$temp_dir/$STAGED_DIR_NAME"

    target_parent="$(dirname "$target_root")"
    target_name="$(basename "$target_root")"
    rollback_root="$target_parent/${target_name}.pre-restore-$(timestamp)"

    log "Creating rollback copy by moving current data to: $rollback_root"
    mv "$target_root" "$rollback_root"

    log "Recreating target directory: $target_root"
    mkdir -p "$target_root"

    log "Restoring data into target directory"
    ditto -V "$staged_root" "$target_root"

    remove_lock_files "$target_root"

    log "Restore completed"
    log "Restored size: $(human_size "$target_root")"
    log "Rollback preserved at: $rollback_root"
}

main() {
    if [ "$(uname -s)" != "Darwin" ]; then
        die "This script is for macOS only"
    fi

    case "${1:-}" in
        backup)
            shift
            [ "$#" -eq 0 ] || die "backup does not accept extra arguments"
            backup_command
            ;;
        restore)
            shift
            [ "$#" -le 1 ] || die "restore accepts at most one archive path"
            restore_command "${1:-}"
            ;;
        -h|--help|"")
            usage
            ;;
        *)
            usage >&2
            die "Unknown command: $1"
            ;;
    esac
}

main "$@"
