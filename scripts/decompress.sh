#!/bin/bash

set -euo pipefail

# Support both Apple Silicon and Intel Homebrew installations.
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"

# Prevent external settings from overriding decompression options.
unset TAR_OPTIONS XZ_OPT XZ_DEFAULTS

fail()
{
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

command -v gtar >/dev/null || fail "GNU tar is unavailable."
command -v xz >/dev/null || fail "XZ is unavailable."

[[ $# -gt 0 ]] || exit 0

# Validate all selected archives before extracting anything.
for archive in "$@"; do
    [[ -f "$archive" ]] ||
        fail "Not a regular file: $archive"

    case "$archive" in
        *.tar.xz|*.txz)
            ;;
        *)
            fail "Unsupported archive format: $archive"
            ;;
    esac
done

# Optional progress support; keep the original streaming path if not installed.
progressEnabled=0
progressSupport="$HOME/Library/Application Support/TarXZProgress/progress.sh"
if [[ -r "$progressSupport" ]]; then
    source "$progressSupport"
fi

# Ensure the UI and its private files are removed on failure or interruption.
trap 'if [[ "$progressEnabled" -eq 1 ]]; then progressStop; fi' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# Stream directly from XZ into GNU tar.
# Consume the remaining stream to complete XZ integrity checking.
decompressStream()
{
    xz --decompress \
       --stdout \
       --threads=0 \
       --memlimit-mt-decompress=50% \
       -- "$archive"
}

extractStream()
{
    gtar --extract \
         --file=- \
         --directory="$destination" \
         --no-same-owner \
         --no-same-permissions &&
    cat >/dev/null
}

extractWithProgress()
{
    # XZ index metadata provides the uncompressed size, without decoding.
    # An unavailable index is not an error here; the pipeline verifies it.
    if totalBytes=$(LC_ALL=C xz --robot --list -- "$archive" 2>/dev/null |
        /usr/bin/awk -F '\t' '$1 == "totals" { print $5; found=1 } END { if (!found) exit 1 }'); then
        progressSetTotal "$totalBytes"
    fi
    decompressStream | progressStream | extractStream
}

# Extract each selected archive independently.
for archive in "$@"; do

    # Determine the extraction directory name.
    case "$archive" in
        *.tar.xz)
            baseDestination="${archive%.tar.xz}"
            ;;
        *.txz)
            baseDestination="${archive%.txz}"
            ;;
    esac

    if [[ -z "${baseDestination##*/}" ]]; then
        baseDestination="${archive}.extracted"
    fi

    destination="$baseDestination"
    duplicateIndex=1

    # Never overwrite existing files or directories.
    while ! mkdir -- "$destination" 2>/dev/null; do

        if [[ ! -e "$destination" && ! -L "$destination" ]]; then
            fail "Cannot create extraction directory: $destination"
        fi

        if [[ "$duplicateIndex" -eq 1 ]]; then
            destination="${baseDestination}.extracted"
        else
            destination="${baseDestination}.extracted.${duplicateIndex}"
        fi

        duplicateIndex=$((duplicateIndex + 1))
    done

    if declare -F progressStart >/dev/null; then
        progressStart Decompressing "${archive##*/}"
    fi
    extractionFailed=0
    if [[ "$progressEnabled" -eq 1 ]]; then
        if ! progressRun extractWithProgress; then
            if progressCancelled; then
                printf 'Extraction cancelled: %s\n' "$archive" >&2
                printf 'Partial output: %s\n' "$destination" >&2
                exit 130
            fi
            progressErrors
            extractionFailed=1
        fi
    elif ! decompressStream | extractStream; then
        extractionFailed=1
    fi
    if [[ "$progressEnabled" -eq 1 ]]; then
        progressStop
    fi
    if [[ "$extractionFailed" -eq 1 ]]; then
        printf 'Extraction failed: %s\n' "$archive" >&2
        printf 'Partial output: %s\n' "$destination" >&2
        exit 1
    fi

done
