# FruitDesktop

FruitDesktop is a native macOS desktop interface that renders installed applications as interactive fruits on a 3D tree. It scans this Mac at runtime; the app list and icons are not hard-coded.

## Requirements

- macOS 12.0 or later
- Apple Silicon or Intel Mac
- Xcode 27.2, or compatible Xcode Command Line Tools, to build from source

## Build and run

```bash
./build.sh --test
open build/FruitDesktop.app
```

To install for the current user:

```bash
./build.sh --install
```

The default signature is ad-hoc. A Developer ID signature and notarization are required before distributing outside the local development machine.

## Runtime behavior

- Scans `/Applications`, `/System/Applications`, and `~/Applications` for installed apps and reads real icons and bundle identifiers.
- Opens selected apps through macOS LaunchServices.
- Synchronizes desktop files, wallpaper, Dock entries, and supported menu-bar status data.
- Reads system messages, notifications, calendars, and reminders only after the relevant macOS permissions are granted.

## Validation

`./build.sh --test` performs a Release build, code-signature verification, and a GUI self-test. The self-test writes `build/selftest.json` and `build/selftest.png` and fails the command if either artifact is missing.

## License

Personal use and modification are permitted. Modified distributions must retain attribution and provide their source under the same license. Commercial use is prohibited. See [LICENSE](LICENSE).
