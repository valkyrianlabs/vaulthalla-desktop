---
title: Install Vaulthalla Desktop
navTitle: Install
description: Install Vaulthalla Desktop from the signed DMG or Homebrew, alone or with a server on the same Mac, then open it and keep it up to date.
order: 11
status: published
tags:
  - install
  - homebrew
  - updates
---

# Install Vaulthalla Desktop

Vaulthalla Desktop ships as one signed and notarized DMG and as a Homebrew cask that installs that same DMG. Both
paths give you the same app, which then updates itself.

:::toc[On this page]{depth="2" theme="compact"}
:::

## Requirements

- An Apple Silicon Mac. Intel Macs are not supported.
- macOS 27 or later.
- A Vaulthalla server to pair with, version 1.17.0 or later. It can run on this Mac or anywhere this Mac can reach.

## Choose an install path

:::tabs{default="dmg"}

:::tab[DMG]{value="dmg"}
Download `Vaulthalla-<version>.dmg` and its `.sha256` from the
[latest release](https://github.com/valkyrianlabs/vaulthalla-desktop-releases/releases/latest). To check the
download before opening it:

```bash
shasum -a 256 -c Vaulthalla-<version>.dmg.sha256
```

Open the DMG and drag **Vaulthalla** onto the **Applications** folder beside it. Run it from Applications, not from
the disk image: the [AI app integration](/ai-apps) needs a path that lasts.
:::

:::tab[Homebrew, Desktop only]{value="brew"}
For Macs that manage nodes on other machines:

```bash
brew install --cask valkyrianlabs/tap/vaulthalla-desktop
```

Naming the cask in full taps `valkyrianlabs/tap` and trusts that cask. The cask installs the same DMG into
`/Applications`.
:::

:::tab[Homebrew, with a server]{value="meta"}
To run a server on this Mac and manage it with Desktop, install the `vaulthalla` meta cask. It installs nothing
itself and depends on `vaulthalla-desktop` and `vaulthalla-server`, so each installs and upgrades to its own latest
release. Homebrew loads dependency casks only from a trusted tap, so trust the tap once:

```bash
brew trust valkyrianlabs/tap
brew install --cask valkyrianlabs/tap/vaulthalla
```

The server part asks for your password and sets up the service. The install ends by opening Vaulthalla Desktop
once, already set up with the server on this Mac: there is no pairing code, because your macOS account is the
proof. See [This Mac's own server](/getting-started/pairing#this-macs-own-server) and the server's
[Install On macOS](https://vaulthalla.io/docs/server/macos/installation).
:::

:::

Desktop doesn't bundle the server. On a Mac that only manages other machines, install Desktop alone.

## First launch

Open Vaulthalla from Applications. It is signed with the Developer ID of Valkyrian Labs LLC (team `ZG2G6V7GLC`) and
notarized by Apple, so macOS opens it without warnings.

On the first launch:

- The main window opens. With no node paired yet, start with **Add Node…** (⌘N), unless a server on this Mac was set
  up on its own.
- Vaulthalla appears in the menu bar. Closing the window doesn't quit it: it keeps watching your nodes from there.
  See [Menu bar and notifications](/menu-bar).
- Vaulthalla registers itself to open at login, once. It then appears in the Dock and menu bar with the window closed. If
  you turn that off, in the app or in System Settings, it stays off. (Version 0.7.0 couldn't do this and said "This
  build can't be a login item."; 0.7.1 fixed it and turns it on once after the update.)
- The first time the menu bar item shows, macOS asks whether Vaulthalla may send notifications.

Then [pair with a node](/getting-started/pairing).

## Updates

Desktop updates itself through Sparkle. Updates are signed, and the app checks for them automatically.

- **Settings › General › Updates** has **Check for updates automatically** and **Check for Updates…**. The same
  command is in the app menu.
- When an update arrives while no window is open, the menu bar panel shows "Vaulthalla <version> is ready" and one
  notification appears. Click either to open the update dialog.
- The Homebrew cask leaves upgrades to Sparkle (`auto_updates true`).

With the meta cask, the server and Desktop upgrade separately. Desktop works with older servers back to 1.17.0, and
shows on each node what needs a newer server.

## What the install does not do

- It doesn't install or start a server, except through the `vaulthalla` meta cask.
- It doesn't install a command-line tool. The `vh` CLI comes with the server.
- It doesn't come from the Mac App Store, and there is no Intel build.

To remove Desktop, see [Uninstall](/troubleshooting#uninstall).
