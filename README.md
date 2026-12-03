# AltTabClone

A small window switcher for macOS, written in Swift. It is an independent project and is not affiliated with the AltTab project.

## Features

- Option+Tab switches between all windows; Option+` switches between the current app's windows.
- Windows are listed in most-recently-used order.
- Keys inside the switcher: W close, M minimize, H hide, Q quit, F fullscreen, S search, arrow keys to move.
- Settings window from the menu-bar icon, with three appearance styles.

## Requirements

- macOS 14 or later, Apple silicon (arm64)
- Xcode command line tools (`swiftc`)
- Accessibility and Screen Recording permissions, requested on first run

## Build and install

```sh
./build.sh      # compiles Sources/*.swift, signs, runs --selftest and --version, installs
./package.sh    # builds dist/AltTabClone-<version>.pkg
./uninstall.sh  # removes the app; --purge also deletes preferences and resets permissions
```

The version is read from the `VERSION` file. `build.sh` signs with a local self-signed identity so macOS permission grants persist across rebuilds; if that is unavailable it falls back to ad-hoc signing.

## Layout

- `Sources/` – app source (`App`, `Windows`, `Switcher`, `SettingsUI`, `Prefs`, `Private`, `main`)
- `build.sh`, `package.sh`, `sign-lib.sh`, `uninstall.sh` – build, packaging and signing scripts
- `CHANGELOG.md` – release notes

## License

MIT, see `LICENSE`.
