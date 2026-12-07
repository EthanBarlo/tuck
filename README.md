<img src="assets/icon.png" width="128" height="128" alt="">

# Tuck

A small app that hides menu bar icons on macOS. It does the main thing Bartender does and little else.

## Install

Download the latest `Tuck-<version>.dmg` from [Releases](https://github.com/EthanBarlo/tuck/releases/latest), open it and drag Tuck to Applications. Releases are signed with a Developer ID and notarized by Apple. Tuck needs macOS 14 or later.

## Using Tuck

Every icon goes in one of three sections:

- **Always:** always in the menu bar.
- **Hidden:** shown when you click the arrow `‹`. They hide again after a delay you choose (15 seconds by default). Tuck waits while your pointer is in the menu bar or a menu is open.
- **Never:** shown only when you ⌥-click the arrow.

Right-click the arrow for **Arrange Icons…**, the auto-hide delay and **Launch at Login**.

## Arranging icons

**Arrange Icons…** shows your menu bar as three horizontal rows, one per section, with each icon as it really looks. Drag icons between rows and within them. Nothing changes in the menu bar until you press **Apply**. Closing the window applies any changes you haven't applied, and **Revert** throws them away.

When you press Apply, Tuck:

1. Moves the icons that are off-screen. On a crowded bar, especially one with a notch, macOS takes icons that don't fit off the screen, so they can't be dragged. Tuck saves the icon's new position in its app's settings, under `NSStatusItem Preferred Position <name>`, then quickly quits and reopens that app. It asks you before reopening anything. It never force-quits an app, and it can't do this for macOS's own icons (Wi-Fi, Battery and so on).
2. ⌘-drags the visible icons into place, the same way you would.
3. Checks the result. The order of icons inside Never isn't kept, because most of them are off-screen anyway.

### Permissions

- **Accessibility:** needed to read where icons are and to move them.
- **Screen Recording:** needed to show real icon images and to move off-screen icons. Without it, the window shows app icons instead.

The **Open Settings** and **Allow…** buttons open the right page of System Settings with a small panel underneath it. Drag Tuck from the panel into the list, then turn on its switch. Once it's on, Tuck closes System Settings and comes back to the Arrange window. After Screen Recording, it relaunches itself, since macOS only applies that permission to a fresh launch.

Tuck only uses these while the Arrange window is open. The rest of the time it just sits in the menu bar. It doesn't poll, take screenshots or run anything in the background.

## How hiding works

Tuck owns three menu bar items. Reading right to left: the arrow `‹`, a solid divider `│` and a dotted divider `┊`. Always icons sit right of `│`, Hidden icons between `┊` and `│`, and Never icons left of `┊`. To hide a section, Tuck makes its divider 10,000 points wide, which pushes every icon to its left off the screen.

If the dividers end up out of order, hiding could push the arrow off-screen too. Tuck checks the order first. If it's wrong, it shows everything and explains how to fix it.

To remove an app's icon completely, use **System Settings ▸ Menu Bar ▸ Allow in the Menu Bar**.

## Build

Requires Xcode command line tools (Swift 6) and macOS 14 or later.

```sh
make run       # build and launch build/Tuck.app
make install   # copy to /Applications and launch
```

The build signs Tuck with your "Developer ID Application" certificate, falling back to "Apple Development". macOS ties permissions to the signature, so with a Developer ID, permissions survive rebuilds and are shared with release copies. Set `TUCK_SIGN_IDENTITY` to choose a different certificate. Without one, Tuck is signed ad hoc and you'll need to grant permissions again after each build.

`build/Tuck.app/Contents/MacOS/Tuck --arrange` opens the Arrange window on launch.

Tuck logs to the unified log under the subsystem `io.github.ethanbarlo.tuck`:

```sh
/usr/bin/log show --last 10m --predicate 'subsystem == "io.github.ethanbarlo.tuck"' --style compact
```

### Icon

The app icon is an Icon Composer document, `Resources/Tuck.icon`. After editing it, run `make icon` (needs Xcode 26). That regenerates `Resources/Assets.car`, the Liquid Glass icon macOS 26 uses, and `Resources/Tuck.icns`, the fallback for macOS 14 and 15. Both are committed, so building Tuck doesn't need Xcode.

## Releasing

```sh
make release VERSION=1.2.0
```

This builds a universal app (Apple silicon and Intel) and signs it with your "Developer ID Application" certificate and the hardened runtime. It puts the app in a disk image, has Apple notarize it, and staples the ticket. Then it checks that Gatekeeper accepts it, tags `v1.2.0` and publishes a GitHub release with the disk image. It refuses to run unless `main` is clean and in sync with `origin/main`. `DRY_RUN=1 ./scripts/release.sh 1.2.0` does everything except tag and publish.

One-time setup: create an app-specific password at [account.apple.com](https://account.apple.com) (Sign-In and Security ▸ App-Specific Passwords), then save it to your keychain:

```sh
xcrun notarytool store-credentials tuck-notary --apple-id <your Apple ID> --team-id <your team ID>
```
