# macOS TAR.XZ Finder Integration

Native AppKit menu-bar progress for `Compress xz` and `Decompress xz`. The Automator gear is unchanged. No resident process is needed. Each job launches a separate accessory `.app` via Launch Services. Progress appears after roughly one second of helper runtime, then disappears at the end of the archive operation.

## Install or upgrade

From the repository checkout (or the extracted complete release archive), run:

```sh
./install.sh
./install.sh test-xz
```

Finish any ongoing archive jobs and Finder copy operations first. The installer restarts Finder by default after refreshing Services; use `./install.sh install --no-restart-finder` to skip the restart. No sudo is needed. Existing Homebrew dependencies (`gnu-tar`, `xz`, `pv`) are reused; missing ones are installed if Homebrew is available. If Apple Command Line Tools are missing, the installer starts Apple's installation and asks you to rerun it afterwards. The helper is compiled and ad-hoc signed locally, not notarized. It is installed at `~/Library/Application Support/TarXZProgress/TarXZProgress.app`. Both workflows are replaced in `~/Library/Services/` without merging old bundles. The installer verifies the signature and installed workflow contents. Normal installation errors trigger rollback. A hard kill, power loss or interrupted filesystem operation may require manual recovery from the snapshot.

`test-xz` compresses a rate-limited stream of zero bytes with XZ (`-6 --threads=2` for a lightweight test; production settings are unchanged). It requires at least two increasing intermediate worker samples. The original `test` remains available to verify the pv-driven decompression indicator. No archive is written by either test. The helper acknowledges creation of its status item via a private temporary file. A PASS confirms the acknowledgement and numeric pv samples, not that the menu item was actually visible on the display. Check the menu bar visually. Then use Finder's Quick Actions on a sufficiently large selection; very short jobs may not display a bar.

## Progress panel, cancellation and menu bar placement

Click the compact bar to open the native AppKit popover. It uses standard label colors for light and dark appearances, a graphical progress bar, transferred/total bytes, percentage, processing speed, elapsed time and ETA. The red Cancel compression / Cancel decompression button requests cancellation of only that job. Once cancellation wins, the button becomes disabled; the workflow terminates its own pipeline process group and waits before cleanup. Cancellation exits with status 130, so Automator may display a cancellation/error notification.

- Compression removes the incomplete temporary archive and preserves any existing destination archive. A completed archive is published only after the pipeline succeeds and finalization wins the atomic decision.
- A successful extraction publishes a single top-level folder under its original name. Archives with loose files, multiple top-level entries, or no entries use a folder named after the archive. Name conflicts add `.extracted`, then `.extracted.2` and so on. Failed or cancelled extractions keep partial contents in the reported hidden staging directory and stop processing the remaining selected archives.
- Cancellation is cooperative with OS signal handling; blocked I/O can delay termination. Once finalization has won, cancellation is no longer available. Disabling progress also disables the custom cancel button.
- Run `./install.sh test` or `./install.sh test-xz`, click the progress item, and try Cancel. Exit status 130 is expected. For a normal completion test, run again without cancelling.
- Hold **Command (⌘)** and drag the progress item toward the clock, as close to the Automator gear as macOS permits. The smaller status item uses an AppKit autosave name; the first active job reuses the same saved slot, and concurrent jobs reserve distinct names. macOS controls placement and whether an item fits beside the camera notch. It cannot be guaranteed to sit next to the system gear. If necessary, hide or move less useful status items first. No private positioning preferences or other apps' menu items are modified.

## Uninstall

```sh
./uninstall.sh
# or ./install.sh uninstall
```

This removes the helper from its active location and restores the original workflows (or removes them if absent before installation). For an exact match to the previously shipped v1 or v2 workflows, the original baseline is taken from the supplied `Backup.tar.xz`. For other pre-existing workflows, the actual pre-install copies are saved. The original baseline is retained across upgrades and uninstall/reinstall. Unrelated Services are untouched. Homebrew packages, diagnostics and recovery snapshots are deliberately retained; they can be removed manually after verifying recovery is no longer needed. Finder refresh/restart also happens on uninstall; `--no-restart-finder` is supported.

Backups are stored outside `~/Library/Services/` in `~/Library/Application Support/TarXZProgress Backups/`. `original-services/` is the baseline; each `transaction.*` directory contains a `manifest.tsv` and `previous/` with the numbered items that were present before that operation. A leftover `.installer-lock` after a hard interruption should only be removed after checking no installer is running. To restore a snapshot manually, close archive jobs, move current affected files aside, and copy each numbered item to the corresponding path in the manifest. Do not copy a backup folder wholesale into Services.

## Troubleshooting

```sh
./install.sh doctor
./install.sh test-xz
./install.sh test
tail -n 50 "$HOME/Library/Logs/TarXZProgress.log"
```

`doctor` verifies the paths, dependencies, signature and workflows against this package. The log is created only on progress errors and may not exist. The test distinguishes a helper/pv failure from a Finder-specific failure. If the test succeeds but Finder does not show progress, check for menu bar crowding (including the MacBook notch), run a larger job and check the log again. Ensure the Quick Actions are enabled under System Settings > Keyboard > Keyboard Shortcuts > Services; depending on macOS version, also check Extensions / Finder Quick Actions. If Finder still uses stale workflows, log out and back in after completing active jobs. No global service preferences are reset. Do not grant Full Disk Access or disable Gatekeeper merely to troubleshoot this helper.

## Behavior and limitations

- Original XZ settings, direct streaming, atomic archive replacement, extraction collision handling and stream draining are retained. There are no intermediate uncompressed archives.
- Missing helper/pv or synchronous Launch Services rejection: fall back to original direct pipeline. Asynchronous launch failure can leave the progress pipeline active without a visible UI; archive processing still proceeds. The missing acknowledgement is logged for jobs lasting at least four seconds. `export TAR_XZ_PROGRESS=0` after the workflow's PATH line restores the original direct pipeline with no size scan or progress stage.
- Compression totals are obtained from GNU tar itself (`--file=/dev/null --totals`); GNU tar skips regular file payload reads in this mode without sparse options. The count includes archive headers and padding, but concurrent source changes can invalidate it. Compression uses XZ’s own `--verbose` progress from a private pseudo-terminal attached only to stderr. The binary stdin/stdout pipeline is unchanged; no pv stage for compression. XZ uses worker progress internally, although its human-readable sizes are rounded. If the estimate is exceeded beyond rounding tolerance, the UI becomes indeterminate. Decompression retains pv and XZ metadata totals. The bar remains at most 99% while the job is active. Rate and ETA remain estimates.
- One private directory per job; the application checks both the workflow PID and job directory. No shared job UI state. Cancellation is scoped to the owning job's process group; an atomic per-job decision prevents a cancellation/finalization race. Hard-killed workflows may leave temporary directories; the app normally exits when its workflow dies. Do not install/uninstall during running jobs. Concurrent jobs targeting the same archive retain the original semantics.
- Compression adds a GNU tar metadata scan and a lightweight stderr-only monitor. Decompression retains the pv stage. With progress enabled, the workflow supervises its pipeline at 200 ms intervals to allow cancellation; archive data is still streamed directly. No throughput benchmark has been performed.

## Source files

`Services/` contains updated workflow bundles; `OriginalServices/`, `LegacyServices/` and `PreviousServices/` are the original, v1 and v2 bundles used for recovery/migration. `scripts/` contains readable embedded scripts. `v3.patch` contains source and workflow changes against V2 (excluding historical recovery copies). `XZProgress.c` is the stderr-only XZ monitor, compiled locally using Apple clang. `AppInfo.plist` and `TarXZProgress.swift` define the accessory app. `progress.sh` provides optional Bash integration. Prefer the installer over manual patching.

## Validation

The original V3 progress implementation was tested on Linux using actual GNU tar and XZ: strict C compiler warnings, increasing intermediate worker progress samples, archive round trip, exact TAR totals for a directory with hundreds of small files and long filenames, and propagation of an XZ failure. Bash syntax, Swift frontend parsing (not AppKit type checking), workflow XML and package integrity were checked. The V2 installer transaction design is retained, but the V3 installer and PTY behavior require a macOS runtime test. V3.1's cancellation supervision was tested separately on Linux (success, failure, cancellation before start, active pipeline termination, preservation of an unrelated process, and exclusion of late cancellation). AppKit compilation, GUI cancellation, position persistence, appearance and Finder integration for V3.1 still require testing on macOS. There is no claim of full macOS validation or performance benchmarking. The human-readable XZ progress format is not a stable machine-readable API; future XZ versions may require updating the parser. If no samples are emitted, the UI should remain indeterminate until a sample arrives, and `test-xz` will fail.
