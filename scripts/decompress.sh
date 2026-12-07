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
[[ -x /usr/bin/perl ]] || fail "System Perl is unavailable."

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
         --directory="$payload" \
         --no-same-owner \
         --no-same-permissions &&
    cat >/dev/null
}

extractArchive()
{
    local -a pipelineStatus
    if [[ "$progressEnabled" -eq 1 ]]; then
        # The XZ index supplies an advisory total without decoding.
        if totalBytes=$(LC_ALL=C xz --robot --list -- "$archive" 2>/dev/null |
            /usr/bin/awk -F '\t' '$1 == "totals" { print $5; found=1 } END { if (!found) exit 1 }'); then
            progressSetTotal "$totalBytes"
        fi
        decompressStream | progressStream | extractStream
        pipelineStatus=("${PIPESTATUS[@]}")
    else
        decompressStream | extractStream
        pipelineStatus=("${PIPESTATUS[@]}")
    fi

    local xzStatus="${pipelineStatus[0]}"
    local tarStatus="${pipelineStatus[${#pipelineStatus[@]}-1]}"
    # A downstream failure can close the pipe and cause XZ to receive SIGPIPE.
    if [[ "$xzStatus" -ne 0 && "$xzStatus" -ne 141 ]]; then
        printf 'XZ could not decode or verify this archive. If XZ reports corruption or an unexpected end of input, check that the transfer has finished or obtain a fresh copy.\n' >&2
    elif [[ "$tarStatus" -ne 0 ]]; then
        printf 'GNU tar could not extract the archive. See the tar error above.\n' >&2
    elif [[ "$xzStatus" -ne 0 || "${pipelineStatus[1]}" -ne 0 ]]; then
        printf 'The decompression pipeline was interrupted.\n' >&2
    else
        return 0
    fi
    return 1
}

# Reserve a sibling name before publishing. POSIX rename replaces the empty
# reservation itself, so an existing directory cannot become an extra wrapper.
publishDirectory()
{
    local source="$1" baseDestination="$2"
    local destination="$baseDestination" duplicateIndex=1

    while ! mkdir -- "$destination" 2>/dev/null; do
        if [[ ! -e "$destination" && ! -L "$destination" ]]; then
            return 1
        fi

        if [[ "$duplicateIndex" -eq 1 ]]; then
            destination="${baseDestination}.extracted"
        else
            destination="${baseDestination}.extracted.${duplicateIndex}"
        fi
        duplicateIndex=$((duplicateIndex + 1))
    done

    if ! /usr/bin/perl -e '
        rename($ARGV[0], $ARGV[1])
            or die "Cannot publish extracted directory: $!\n";
    ' -- "$source" "$destination"; then
        rmdir -- "$destination" || :
        return 1
    fi
}

# Inspect the actual output once tar and XZ have both succeeded. Include hidden
# entries and keep file names as shell array elements, even if they contain newlines.
publishArchive()
(
    unset GLOBIGNORE
    shopt -s dotglob nullglob
    local entries=("$payload"/*)

    if [[ "${#entries[@]}" -eq 1 && -d "${entries[0]}" && ! -L "${entries[0]}" ]]; then
        publishDirectory "${entries[0]}" "$archiveParent/${entries[0]##*/}" || return 1
        rmdir -- "$payload" || :
    else
        publishDirectory "$payload" "$baseDestination" || return 1
    fi
    rmdir -- "$staging" || :
)

for archive in "$@"; do
    [[ "$archive" == /* ]] || archive="$PWD/$archive"
    archiveParent="${archive%/*}"
    case "$archive" in
        *.tar.xz) baseDestination="${archive%.tar.xz}" ;;
        *.txz)    baseDestination="${archive%.txz}" ;;
    esac
    if [[ -z "${baseDestination##*/}" ]]; then
        baseDestination="${archive}.extracted"
    fi

    staging=$(mktemp -d "$archiveParent/.tar-xz-extract.XXXXXXXX") ||
        fail "Cannot create a staging directory beside: $archive"
    payload="$staging/payload"
    if ! mkdir -- "$payload"; then
        rmdir -- "$staging" || :
        fail "Cannot create extraction directory: $payload"
    fi

    if declare -F progressStart >/dev/null; then
        progressStart Decompressing "${archive##*/}"
    fi
    extractionFailed=0
    if [[ "$progressEnabled" -eq 1 ]]; then
        if ! progressRun extractArchive; then
            if progressCancelled; then
                printf 'Extraction cancelled: %s\n' "$archive" >&2
                printf 'Partial output: %s\n' "$payload" >&2
                exit 130
            fi
            progressErrors
            extractionFailed=1
        fi
    elif ! extractArchive; then
        extractionFailed=1
    fi
    if [[ "$progressEnabled" -eq 1 ]]; then
        progressStop
    fi
    if [[ "$extractionFailed" -eq 1 ]]; then
        printf 'Extraction failed: %s\n' "$archive" >&2
        printf 'Partial output: %s\n' "$payload" >&2
        exit 1
    fi
    if ! publishArchive; then
        printf 'Extracted files are available at: %s\n' "$payload" >&2
        fail "Cannot publish the extraction beside: $archive"
    fi
done
