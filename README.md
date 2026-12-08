# AltTab

A fast, native Windows-style window switcher for macOS. Hold ⌥ and press Tab to see every open window, including windows on other desktops, with live previews.

## Install

1. Download **[AltTab.dmg](https://github.com/angelobaricante/alt-tab/releases/latest/download/AltTab.dmg)**.
2. Open it and drag **AltTab** into **Applications**.
3. Open AltTab from Applications. If macOS says it can't verify the app, open **System Settings → Privacy & Security** and click **Open Anyway**. You only need to do this once.
4. Allow **Accessibility** when asked. This lets AltTab read the ⌥Tab shortcut and switch windows.
5. Optional: allow **Screen Recording** for window previews. Without it, AltTab shows app icons instead.

Requires macOS 14 or later, on Apple silicon or Intel.

## Use

| Key (while holding ⌥) | Action |
| --- | --- |
| Tab / Shift-Tab | Next / previous window |
| ← → ↑ ↓ | Move around the grid |
| ` | Next window of the same app |
| W / M / H | Close / minimize / hide the selected window |
| Q | Quit the selected app |
| Esc | Cancel |
| Release ⌥ | Switch to the selected window |

You can also hover and click a window. Clicking anywhere outside the switcher closes it and opens what you clicked.

The menu bar icon lets you switch the shortcut to ⌘Tab, turn previews off, launch at login and check for updates.

## Updates

AltTab checks for updates once a day and tells you when a new version is out. Turn on **Install Updates Automatically** in the menu bar to have it update quietly in the background. Updates come from this repo's GitHub releases and are signed, so AltTab only installs builds made by the author.

## Build from source

Needs Xcode 26 or later.

```bash
./build.sh            # builds build/AltTab.app
./build.sh install    # builds, copies to /Applications and launches
```

## Releasing

1. Bump `VERSION` and add a matching `## <version>` section to `CHANGELOG.md`.
2. Commit to `main`.
3. Run `./scripts/release.sh`.

The script builds a universal app, signs it with your Developer ID, notarizes it if a `notarytool` profile named `AltTab` exists, then publishes a GitHub release. The release has three files:

- `AltTab.dmg` for new installs
- `AltTab-<version>.zip` for in-app updates
- `appcast.xml`, the update feed

Installed copies read the feed from `releases/latest/download/appcast.xml`, so publishing a release is all it takes to ship an update.

One-time setup on a new Mac:

- **Sparkle signing key.** It lives in your login Keychain under the account `alttab`. Back it up with `.build/artifacts/sparkle/Sparkle/bin/generate_keys --account alttab -x <file>` and keep that file somewhere safe. Without the key you can't ship updates to existing installs.
- **Notarization (recommended).** Run `xcrun notarytool store-credentials AltTab --apple-id <your Apple ID> --team-id VV9H6X2WST` once. Notarized builds open without the Gatekeeper warning.
