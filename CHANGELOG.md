# Changelog

## 9.0.1

Merged the remaining 8.3.0 behaviours: apps without windows listed at the end and reopened on selection, more reliable activation of minimized and stale windows. Junk tiles filtered. Review fixes.

## 9.0.0

### Added
- Two shortcuts: Option+Tab for all windows, Option+` for the current app's windows.
- Windows are listed in most-recently-used order.
- Keys inside the switcher: W close, M minimize, H hide, Q quit, F fullscreen, S search, arrow keys to move.
- Settings window, opened from the menu-bar icon.
- Three appearance styles.

### Changed
- Lower idle CPU use.
- Version is read from the `VERSION` file by `build.sh` and `package.sh`; the binary reports it via `--version`.
- `build.sh` compiles every `Sources/*.swift` file, runs `--selftest` and `--version` after signing, and refuses to install if either fails.
- Builds happen in a local temp dir, not in the iCloud script folder. `ALTTAB_APP_OUT` sets the output location.
- Signing no longer uses `--deep`. `--deep` is kept only for verification.
- `package.sh` produces a single `dist/AltTabClone-<version>.pkg`. The DMG output is removed.
- Installer: a `preinstall` script quits a running copy; a component plist always installs to `/Applications` and allows reinstalling the same version; arm64 only; macOS 14 minimum.
- `uninstall.sh` added; `--purge` also deletes preferences and resets permissions.

### Fixed
- Key-event memory leak in the event tap.
- Switcher could stay stuck after a very fast shortcut press.
- Constant background polling.
- Open at Login re-enabling itself on every launch.
- Switcher stealing keyboard focus.
- Wrong icon after process id reuse.
- Thumbnails cropped instead of fitted.

## 8.1.0
See git/backup history.

## 8.0.1 and earlier
See git/backup history.
