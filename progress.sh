# Shared Bash 3.2-compatible optional progress support. Sourced by Automator.
# Each invocation owns a private directory and one UI process; no shared state.
progressDirectory=""
progressEnabled=0
progressStartTime=0
progressWorker=""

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
    if ! (umask 077; : > "$progressDirectory/bytes" &&
        printf 'cancel\n' > "$progressDirectory/cancel-token" &&
        printf 'finish\n' > "$progressDirectory/finish-token") 2>/dev/null; then
        progressLog 'Cannot create progress sample or decision files.'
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

progressCancelled()
{
    [[ -n "$progressDirectory" && "$progressDirectory/decision" -ef "$progressDirectory/cancel-token" ]]
}

progressWorkerRunning()
{
    # Only the owning shell consults its own job table. Never signal a PID
    # supplied by the UI or enumerate unrelated processes.
    local runningWorker
    for runningWorker in $(jobs -pr; jobs -ps); do
        [[ "$runningWorker" != "$progressWorker" ]] || return 0
    done
    return 1
}

progressTerminateWorker()
{
    [[ -n "$progressWorker" ]] || return 0
    if progressWorkerRunning; then
        # The background subshell leads its own process group. Its pipeline
        # has job control disabled, so all pipeline stages share that group.
        kill -TERM -- "-$progressWorker" 2>/dev/null || :
        # A stopped group must continue to receive the pending termination.
        kill -CONT -- "-$progressWorker" 2>/dev/null || :
    fi
    wait "$progressWorker" 2>/dev/null || :
    progressWorker=""
    return 0
}

progressRun()
{
    # Bash 3.2 job control assigns a dedicated process group, even without a
    # terminal. Keep the parent in charge of all cleanup and publication.
    local result=0 monitorWasEnabled=0
    progressCancelled && return 130
    [[ "$-" != *m* ]] || monitorWasEnabled=1
    set -m
    (
        set +m
        trap - EXIT
        trap 'exit 130' INT TERM HUP
        "$@"
    ) 2>&3 3>&- &
    progressWorker=$!

    while progressWorkerRunning; do
        if progressCancelled; then
            progressTerminateWorker
            [[ "$monitorWasEnabled" -eq 1 ]] || set +m
            return 130
        fi
        /bin/sleep 0.2
    done
    wait "$progressWorker" || result=$?
    progressWorker=""
    [[ "$monitorWasEnabled" -eq 1 ]] || set +m
    progressCancelled && return 130
    [[ "$result" -eq 0 ]] || return "$result"

    # Claim the completion decision before the caller can publish an archive.
    # Hard-link creation is atomic and cannot replace a cancellation request.
    if ! /bin/ln "$progressDirectory/finish-token" "$progressDirectory/decision" 2>/dev/null; then
        progressCancelled && return 130
        progressLog 'Cannot claim finalization decision; refusing to publish output.'
        return 1
    fi
    return 0
# Bash emits asynchronous job notifications on the parent shell stderr.
# Keep worker diagnostics on the original stderr.
} 3>&2 2>/dev/null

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
    # Reap a running pipeline before deleting its private files.
    progressTerminateWorker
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
