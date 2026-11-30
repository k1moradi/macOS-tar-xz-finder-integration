#!/bin/bash

set -euo pipefail

# Support both Apple Silicon and Intel Homebrew installations.
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

# Prevent external settings from overriding compression options.
unset TAR_OPTIONS XZ_OPT XZ_DEFAULTS

fail()
{
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

command -v gtar >/dev/null || fail "GNU tar is unavailable."
command -v xz >/dev/null || fail "XZ is unavailable."
[[ -x /usr/bin/perl ]] || fail "System Perl is unavailable."

[[ $# -gt 0 ]] || exit 0

# Identify common macOS system and user directories.
isCommonDirectory()
{
    local directory="$1"
    local commonDirectory

    for commonDirectory in \
        "/" \
        "/Users" \
        "/Users/Shared" \
        "/Volumes" \
        "/Applications" \
        "/Library" \
        "/System" \
        "$HOME" \
        "$HOME/Desktop" \
        "$HOME/Documents" \
        "$HOME/Downloads" \
        "$HOME/Applications" \
        "$HOME/Library" \
        "$HOME/Movies" \
        "$HOME/Music" \
        "$HOME/Pictures" \
        "$HOME/Public"
    do
        if [[ "$directory" -ef "$commonDirectory" ]]; then
            return 0
        fi
    done

    return 1
}

# Determine the parent directory of the first selected item.
firstSource="${1%/}"
parentDirectory="${firstSource%/*}"
parentDirectory="${parentDirectory:-/}"

sourceNames=()

# Validate all selected items before creating an archive.
for source in "$@"; do
    source="${source%/}"

    [[ "$source" == /* ]] ||
        fail "Invalid source path: $source"

    [[ -e "$source" || -L "$source" ]] ||
        fail "Source does not exist: $source"

    sourceParentDirectory="${source%/*}"
    sourceParentDirectory="${sourceParentDirectory:-/}"
    sourceName="${source##*/}"

    # Reject selections spanning different parent directories.
    [[ "$sourceParentDirectory" -ef "$parentDirectory" ]] ||
        fail "All selected items must share the same parent directory."

    sourceNames+=("$sourceName")
done

# Determine the archive name from the selection.
if [[ ${#sourceNames[@]} -eq 1 ]]; then
    archiveName="${sourceNames[0]}.tar.xz"
elif isCommonDirectory "$parentDirectory"; then
    archiveName="archive.tar.xz"
else
    archiveName="${parentDirectory##*/}.tar.xz"
fi

archive="${parentDirectory%/}/${archiveName}"

# Only allow existing regular files to be overwritten.
if [[ -e "$archive" || -L "$archive" ]]; then
    [[ -f "$archive" && ! -L "$archive" ]] ||
        fail "Destination is not a regular file: $archive"
fi

# Prevent overwriting an archive included in the selection.
for sourceName in "${sourceNames[@]}"; do
    source="${parentDirectory%/}/${sourceName}"

    if [[ "$source" -ef "$archive" ]]; then
        fail "Destination archive is part of the selection: $archive"
    fi
done

# Optional progress support; keep the original streaming path if not installed.
progressEnabled=0
progressSupport="$HOME/Library/Application Support/TarXZProgress/progress.sh"
if [[ -r "$progressSupport" ]]; then
    source "$progressSupport"
fi

# Create a temporary archive on the same filesystem.
temporaryArchive=$(
    mktemp "${parentDirectory%/}/.tar-xz.XXXXXXXX"
)

# Remove incomplete temporary archives on failure or interruption.
cleanup()
{
    if [[ "$progressEnabled" -eq 1 ]]; then
        progressStop
    fi
    rm -f -- "$temporaryArchive" || :
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# Stream directly from GNU tar into the XZ compressor.
# Use maximum standard compression and all available CPU threads.
tarStream()
{
    gtar --create \
         "$@" \
         --directory="$parentDirectory" \
         -- "${sourceNames[@]}"
}

compressStream()
{
    "$@" --compress \
       --stdout \
       -9e \
       --threads=0 \
       --memlimit-compress=max \
       --no-adjust \
       --check=crc64 > "$temporaryArchive"
}

if declare -F progressStart >/dev/null; then
    progressStart Compressing "$archiveName"
fi

compressWithProgress()
{
    # GNU tar's /dev/null dry run counts the actual TAR layout (including
    # headers and padding) without creating an archive or reading file payloads.
    # Concurrent source changes can still invalidate this advisory total.
    if totalBytes=$(LC_ALL=C tarStream --file=/dev/null --totals 2>&1); then
        totalBytes=$(printf '%s\n' "$totalBytes" |
            /usr/bin/awk '/^Total bytes written: [0-9]+/ { print $4 }')
        progressSetTotal "$totalBytes"
    fi
    # Measure XZ worker progress, not bytes queued in its input buffers.
    tarStream --file=- | compressStream progressCompress
}

if [[ "$progressEnabled" -eq 1 ]]; then
    if ! progressRun compressWithProgress; then
        if progressCancelled; then
            printf 'Compression cancelled: %s\n' "$archive" >&2
            exit 130
        fi
        if [[ -s "$progressDirectory/xz-stderr" ]]; then
            cat "$progressDirectory/xz-stderr" >&2 || :
        fi
        fail "Compression failed: $archive"
    fi
else
    tarStream --file=- | compressStream xz
fi

# Atomically replace any existing archive after successful compression.
# POSIX rename avoids accidentally moving the archive into a directory.
/usr/bin/perl -e '
    rename($ARGV[0], $ARGV[1])
        or die "Cannot replace archive: $!\n";
' -- "$temporaryArchive" "$archive"

# Compression and replacement succeeded.
if [[ "$progressEnabled" -eq 1 ]]; then
    progressStop
fi
trap - EXIT
