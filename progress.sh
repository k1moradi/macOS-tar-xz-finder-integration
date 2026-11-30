# Shared Bash 3.2-compatible optional progress support. Sourced by Automator.
# Each invocation owns a private directory and one UI process; no shared state.
progressDirectory=""
progressEnabled=0
progressStartTime=0

progressLog()
{
    # Fail-only diagnostics. Do not log selected paths or archive names.
    local logDirectory="$HOME/Library/Logs"
    (umask 077; mkdir -p "$logDirectory" &&
        printf '%s [pid %s] %s\n' "$(/bin/date '+%Y-%m-%d %H:%M:%S')" "$$" "$*" >> "$logDirectory/TarXZProgress.log") 2>/dev/null || :
    return 0
}

progressStart()
{
    local operation="$1" archiveName="$2"
    local helper="$HOME/Library/Application Support/TarXZProgress/TarXZProgress.app"

    [[ "${TAR_XZ_PROGRESS:-1}" != 0 ]] || return 0
    if [[ ! -x "$helper/Contents/MacOS/TarXZProgress" ]]; then
        progressLog 'Application helper missing; using direct pipeline.'
        return 0
    fi
    if [[ "$operation" == Compressing && ! -x "$HOME/Library/Application Support/TarXZProgress/xz-progress" ]]; then
        progressLog 'XZ progress monitor missing; using direct pipeline.'
        return 0
    fi
    if [[ "$operation" != Compressing ]] && ! command -v pv >/dev/null; then
        progressLog 'pv missing from workflow PATH; using direct pipeline.'
        return 0
    fi

    if ! progressDirectory=$(mktemp -d "${TMPDIR:-/tmp}/tar-xz-progress.XXXXXXXX" 2>/dev/null); then
        progressDirectory=""
        progressLog 'Cannot create private progress directory.'
        return 0
    fi
    if ! (umask 077; : > "$progressDirectory/bytes") 2>/dev/null; then
        progressLog 'Cannot create progress sample file.'
        progressStop
        return 0
    fi

    # Launch through the logged-in user's Launch Services session; never activate
    # or reuse an existing instance, because concurrent jobs own separate tokens.
    if ! /usr/bin/open -g -n -a "$helper" --args --job "$progressDirectory" "$$" "$operation" "$archiveName" \
        </dev/null >/dev/null 2> "$progressDirectory/launch-error"; then
        progressLog 'Launch Services rejected the helper; using direct pipeline.'
        # open diagnostics can include the helper path; retain them locally.
        if [[ -s "$progressDirectory/launch-error" ]]; then
            progressLog "$(/usr/bin/head -n 1 "$progressDirectory/launch-error")"
        fi
        progressStop
        return 0
    fi
    progressStartTime=$SECONDS
    progressEnabled=1
    return 0
}

progressSetTotal()
{
    # Zero or unavailable sizes leave the UI indeterminate. This is advisory only.
    if [[ "$progressEnabled" -eq 1 && "$1" =~ ^[0-9]+$ && "$1" != 0 ]]; then
        printf '%s\n' "$1" > "$progressDirectory/total" 2>/dev/null || :
    fi
    return 0
}

progressStream()
{
    # Numeric byte counts are separate from archive data. No size/rate limiting.
    LC_ALL=C pv --numeric --bytes --interval 1 2> "$progressDirectory/bytes"
}

progressCompress()
{
    LC_ALL=C "$HOME/Library/Application Support/TarXZProgress/xz-progress" \
        "$progressDirectory/bytes" "$progressDirectory/xz-stderr" xz "$@"
}

progressErrors()
{
    # Report pv diagnostics only on a failed pipeline, not its numeric samples.
    if [[ "$progressEnabled" -eq 1 ]]; then
        /usr/bin/awk '!/^[[:space:]]*[0-9]+[[:space:]]*$/ && NF' \
            "$progressDirectory/bytes" >&2 || :
    fi
    return 0
}

progressStop()
{
    # The helper notices the removed directory (or dead workflow) and exits.
    # Do not signal a possibly recycled PID or block archive completion on UI.
    if [[ -n "$progressDirectory" ]]; then
        if [[ "$progressEnabled" -eq 1 && $((SECONDS - progressStartTime)) -ge 4 && ! -f "$progressDirectory/ready" ]]; then
            progressLog 'App did not acknowledge status-item creation; run install.sh doctor and test.'
        fi
        rm -rf -- "$progressDirectory" || :
    fi
    progressDirectory=""
    progressEnabled=0
    return 0
}
