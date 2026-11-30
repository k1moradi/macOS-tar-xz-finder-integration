#!/bin/bash
# Per-user installer; macOS system Bash 3.2 compatible. No sudo or system writes.
set -euo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
umask 077

fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }
warn() { printf 'Warning: %s\n' "$*" >&2; }
usage() {
    cat <<'USAGE'
Usage: ./install.sh [install|uninstall|doctor|test|test-xz] [--no-restart-finder]
  install    Install/upgrade helper, dependencies and both Quick Actions (default).
  uninstall  Remove helper and restore pre-install workflows (or their absence).
  doctor     Check installed files, dependencies and signature; show diagnostics.
  test       Display a real pv-driven progress bar for approximately 10 seconds.
  test-xz    Verify XZ worker progress during a rate-limited compression test.
USAGE
}
operation="${1:-install}"
if [[ $# -gt 0 ]]; then shift; fi
case "$operation" in -h|--help|help) usage; exit 0;; --install) operation=install;; --uninstall) operation=uninstall;; --doctor) operation=doctor;; --test) operation=test;; esac
restartFinder=1
if [[ "$operation" == --no-restart-finder ]]; then operation=install; restartFinder=0; fi
if [[ "${1:-}" == --no-restart-finder ]]; then restartFinder=0; shift; fi
[[ $# -eq 0 ]] || { usage >&2; exit 2; }
case "$operation" in install|uninstall|doctor|test|test-xz) ;; *) usage >&2; exit 2;; esac
[[ "$(uname -s)" == Darwin ]] || fail 'This installer requires macOS.'
[[ "$EUID" -ne 0 ]] || fail 'Run as your own logged-in user, without sudo.'
sourceDirectory="$(cd -- "$(dirname -- "$0")" && pwd -P)"
servicesDirectory="$HOME/Library/Services"
supportDirectory="$HOME/Library/Application Support/TarXZProgress"
backupDirectory="$HOME/Library/Application Support/TarXZProgress Backups"
app="$supportDirectory/TarXZProgress.app"
logFile="$HOME/Library/Logs/TarXZProgress.log"
workflowNames=('Compress xz.workflow' 'Decompress xz.workflow')

refreshServices() {
    # Do not flush preferences or reset the global Launch Services database.
    if ! /System/Library/CoreServices/pbs -update; then
        warn 'Services refresh failed. Log out and back in if Finder shows stale actions.'
    fi
    if [[ "$restartFinder" -eq 1 ]]; then
        /usr/bin/killall Finder 2>/dev/null || :
        /usr/bin/open -a Finder >/dev/null 2>&1 || warn 'Open Finder manually.'
    fi
}

checkWorkflow() {
    local bundle="$1"
    [[ -d "$bundle" && ! -L "$bundle" ]] || return 1
    /usr/bin/plutil -lint "$bundle/Contents/Info.plist" "$bundle/Contents/document.wflow" >/dev/null
}

ensureDependencies() {
    local executable package
    if ! /usr/bin/xcrun --find swiftc >/dev/null 2>&1; then
        /usr/bin/xcode-select --install || :
        fail 'Finish installing Command Line Tools, then rerun this installer.'
    fi
    for executable in gtar xz pv; do
        if ! command -v "$executable" >/dev/null; then
            command -v brew >/dev/null || fail 'Homebrew is required for missing dependencies. Install it from https://brew.sh/ and rerun.'
            package="$executable"
            [[ "$executable" != gtar ]] || package=gnu-tar
            brew install "$package"
            command -v "$executable" >/dev/null || fail "Dependency not found after installation: $executable"
        fi
    done
}

runDoctor() {
    local failures=0 executable name
    for executable in gtar xz pv; do
        if command -v "$executable"; then :; else warn "Missing: $executable"; failures=1; fi
    done
    if [[ -r "$supportDirectory/progress.sh" ]] && /bin/bash -n "$supportDirectory/progress.sh" &&
       /usr/bin/cmp -s "$sourceDirectory/progress.sh" "$supportDirectory/progress.sh" &&
       /usr/bin/cmp -s "$sourceDirectory/AppInfo.plist" "$app/Contents/Info.plist" &&
       [[ -x "$supportDirectory/xz-progress" ]] && /usr/bin/codesign --verify --strict "$supportDirectory/xz-progress" &&
       [[ -x "$app/Contents/MacOS/TarXZProgress" ]] && /usr/bin/codesign --verify --strict "$app"; then
        printf 'Helper, shell support and code signature: OK\n'
    else warn 'Helper installation invalid.'; failures=1; fi
    for name in "${workflowNames[@]}"; do
        if checkWorkflow "$servicesDirectory/$name" &&
           /usr/bin/diff -qr "$sourceDirectory/Services/$name" "$servicesDirectory/$name"; then
            printf '%s: current version\n' "$name"
        else warn "$name missing or differs from this package."; failures=1; fi
    done
    if [[ "${TAR_XZ_PROGRESS:-1}" == 0 ]]; then warn 'TAR_XZ_PROGRESS=0 in this shell.'; fi
    if [[ -f "$logFile" ]]; then printf '\nRecent failure diagnostics:\n'; /usr/bin/tail -n 30 "$logFile"; fi
    return "$failures"
}

runTestStream() {
    /bin/dd if=/dev/zero bs=1048576 count=10 2>/dev/null |
        LC_ALL=C pv --numeric --bytes --interval 1 --rate-limit 1048576 2> "$progressDirectory/bytes" >/dev/null
}

runTest() {
    runDoctor || fail 'Repair the installation before testing.'
    source "$supportDirectory/progress.sh"
    trap 'progressStop' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    progressStart Testing 'TarXZProgress self-test'
    [[ "$progressEnabled" -eq 1 ]] || fail "Could not start helper. Check $logFile"
    progressSetTotal 10485760
    printf 'Watch the menu bar for the next 10 seconds. Click the indicator for details.\n'
    if ! progressRun runTestStream; then
        if progressCancelled; then printf 'Self-test cancelled.\n'; exit 130; fi
        fail 'pv self-test failed.'
    fi
    [[ -f "$progressDirectory/ready" ]] || fail "Helper did not acknowledge status-item creation. Check $logFile"
    /usr/bin/awk '/^[[:space:]]*[0-9]+[[:space:]]*$/ && $1 > 0 { found=1 } END { exit !found }' "$progressDirectory/bytes" || fail 'pv did not emit numeric byte samples.'
    printf 'PASS: helper acknowledged status item and pv emitted byte counts. Confirm that you saw the indicator.\n'
}

runXZTestStream() {
    /bin/dd if=/dev/zero bs=1048576 count=10 2>/dev/null |
        pv --quiet --rate-limit 1048576 |
        progressCompress --compress --stdout -6 --threads=2 >/dev/null
}

runXZTest() {
    runDoctor || fail 'Repair the installation before testing.'
    source "$supportDirectory/progress.sh"
    trap 'progressStop' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    trap 'exit 129' HUP
    progressStart Compressing 'XZ worker progress self-test'
    [[ "$progressEnabled" -eq 1 ]] || fail "Could not start helper. Check $logFile"
    progressSetTotal 10485760
    printf 'Watch for increasing percentages over the next 10 seconds.\n'
    if ! progressRun runXZTestStream; then
        if progressCancelled; then printf 'XZ self-test cancelled.\n'; exit 130; fi
        [[ ! -s "$progressDirectory/xz-stderr" ]] || cat "$progressDirectory/xz-stderr" >&2
        fail 'XZ compression self-test failed.'
    fi
    [[ -f "$progressDirectory/ready" ]] || fail "Helper did not acknowledge status-item creation. Check $logFile"
    /usr/bin/awk '$1 ~ /^[0-9]+$/ && $1 > 0 && $1 < 10485760 && $1 > previous { previous=$1; ++count } END { exit !(count >= 2) }' "$progressDirectory/bytes" || fail 'XZ did not emit at least two increasing intermediate progress samples.'
    printf 'PASS: XZ emitted increasing intermediate worker progress samples. Confirm the menu bar moved.\n'
}

case "$operation" in doctor) runDoctor; exit $?;; test) runTest; exit $?;; test-xz) runXZTest; exit $?;; esac

# Complete all archive jobs and Finder copy operations before installing/uninstalling.
mkdir -p "$servicesDirectory" "$backupDirectory"
[[ ! -L "$backupDirectory" && ! -L "$supportDirectory" && ! -L "$servicesDirectory" ]] || fail 'Refusing to replace symlinked installation directories.'
lockDirectory="$backupDirectory/.installer-lock"
mkdir "$lockDirectory" 2>/dev/null || fail "Another installer may be running. If not, remove the empty lock: $lockDirectory"
snapshot=""
transactionCount=0
transactionTargets=()
transactionHadOriginal=()
committed=0
cleanup() {
    local result=$? index target previous rollbackFailed=0
    trap - EXIT INT TERM HUP
    if [[ "$committed" -eq 0 && "$transactionCount" -gt 0 ]]; then
        warn 'Operation interrupted or failed; restoring previous files.'
        for ((index=transactionCount-1; index>=0; --index)); do
            target="${transactionTargets[index]}"
            previous="$snapshot/previous/$index"
            if [[ -e "$previous" || -L "$previous" ]]; then
                rm -rf -- "$target" && mv -- "$previous" "$target" || rollbackFailed=1
            elif [[ "${transactionHadOriginal[index]}" == 0 ]]; then
                rm -rf -- "$target" || rollbackFailed=1
            fi
        done
        [[ "$rollbackFailed" -eq 0 ]] || warn "Rollback incomplete; recover files from $snapshot/previous."
    fi
    if [[ -n "$snapshot" ]]; then rm -rf -- "$snapshot/staged" || :; fi
    rmdir "$lockDirectory" || :
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

snapshot=$(mktemp -d "$backupDirectory/transaction.XXXXXXXX")
mkdir -p "$snapshot/previous" "$snapshot/staged"

# Keep the first baseline across upgrades. If upgrading v1, its known bundles
# match the supplied legacy copies, so restore the user's supplied original backup.
baseline="$backupDirectory/original-services"
if [[ ! -d "$baseline" ]]; then
    mkdir "$snapshot/staged/baseline"
    for name in "${workflowNames[@]}"; do
        current="$servicesDirectory/$name"
        [[ ! -L "$current" ]] || fail "Refusing to replace symlink: $current"
        if [[ -e "$current" ]]; then
            checkWorkflow "$current" || fail "Invalid existing workflow: $current"
            if /usr/bin/diff -qr "$sourceDirectory/LegacyServices/$name" "$current" >/dev/null ||
               /usr/bin/diff -qr "$sourceDirectory/PreviousServices/$name" "$current" >/dev/null ||
               /usr/bin/diff -qr "$sourceDirectory/Services/$name" "$current" >/dev/null; then
                /usr/bin/ditto "$sourceDirectory/OriginalServices/$name" "$snapshot/staged/baseline/$name"
            else
                /usr/bin/ditto "$current" "$snapshot/staged/baseline/$name"
            fi
        fi
    done
    mv -- "$snapshot/staged/baseline" "$baseline"
fi

# The original is moved out before the staged replacement is moved in, avoiding
# Finder's folder-merge behavior. Keep exact pre-operation copies for recovery.
replacePath() {
    local target="$1" replacement="$2" index="$transactionCount" hadOriginal=0
    [[ ! -L "$target" ]] || fail "Refusing to replace symlink: $target"
    if [[ -e "$target" ]]; then hadOriginal=1; fi
    transactionTargets[index]="$target"
    transactionHadOriginal[index]="$hadOriginal"
    transactionCount=$((transactionCount + 1))
    printf '%s\t%s\n' "$index" "$target" >> "$snapshot/manifest.tsv"
    if [[ "$hadOriginal" -eq 1 ]]; then mv -- "$target" "$snapshot/previous/$index"; fi
    if [[ -n "$replacement" ]]; then mv -- "$replacement" "$target"; fi
}

if [[ "$operation" == install ]]; then
    ensureDependencies
    stagedSupport="$snapshot/staged/support"
    stagedApp="$stagedSupport/TarXZProgress.app"
    mkdir -p "$stagedApp/Contents/MacOS"
    cp "$sourceDirectory/AppInfo.plist" "$stagedApp/Contents/Info.plist"
    /usr/bin/plutil -lint "$stagedApp/Contents/Info.plist" >/dev/null
    /usr/bin/xcrun swiftc -swift-version 5 -parse-as-library -O -framework AppKit \
        "$sourceDirectory/TarXZProgress.swift" -o "$stagedApp/Contents/MacOS/TarXZProgress"
    /usr/bin/xcrun clang -std=c17 -O2 -Wall -Wextra -Wpedantic -Werror \
        "$sourceDirectory/XZProgress.c" -o "$stagedSupport/xz-progress"
    /usr/bin/codesign --force --sign - "$stagedSupport/xz-progress"
    /usr/bin/codesign --force --sign - "$stagedApp"
    /usr/bin/codesign --verify --strict "$stagedApp"
    cp "$sourceDirectory/progress.sh" "$stagedSupport/progress.sh"
    /bin/bash -n "$stagedSupport/progress.sh"
    for name in "${workflowNames[@]}"; do
        checkWorkflow "$sourceDirectory/Services/$name" || fail "Invalid bundled workflow: $name"
        /usr/bin/ditto "$sourceDirectory/Services/$name" "$snapshot/staged/$name"
    done
    replacePath "$supportDirectory" "$stagedSupport"
    for name in "${workflowNames[@]}"; do
        replacePath "$servicesDirectory/$name" "$snapshot/staged/$name"
        touch "$servicesDirectory/$name" "$servicesDirectory/$name/Contents/document.wflow"
    done
    runDoctor || fail 'Post-install verification failed.'
else
    for name in "${workflowNames[@]}"; do
        if [[ -e "$baseline/$name" ]]; then
            checkWorkflow "$baseline/$name" || fail "Invalid original backup: $name"
            /usr/bin/ditto "$baseline/$name" "$snapshot/staged/$name"
        fi
    done
    for name in "${workflowNames[@]}"; do
        replacement=""
        [[ ! -e "$snapshot/staged/$name" ]] || replacement="$snapshot/staged/$name"
        replacePath "$servicesDirectory/$name" "$replacement"
    done
    replacePath "$supportDirectory" ""
fi
committed=1
refreshServices
printf '\n%s completed. Recovery snapshot: %s\n' "$operation" "$snapshot"
if [[ "$operation" == install ]]; then
    printf 'Run ./install.sh test-xz to verify compression progress, then test from Finder.\n'
else
    printf 'Original workflows restored (or removed if originally absent). Backups, logs and Homebrew dependencies retained.\n'
fi
