---
title: Getting started
navTitle: Getting started
description: Install Vaulthalla Desktop, open it for the first time and pair it with your first Vaulthalla node.
order: 10
status: published
tags:
  - install
  - pairing
---

# Getting started

Getting from nothing to a working Desktop takes three steps: install the app, open it once, and pair it with a node.
If the server runs on the same Mac, the last step happens on its own.

:::toc[On this page]{depth="2" theme="compact"}
:::

## The short version

:::steps

### Install Desktop

Download the DMG from the
[releases page](https://github.com/valkyrianlabs/vaulthalla-desktop-releases/releases/latest) and drag Vaulthalla
into Applications, or use Homebrew:

```bash
brew install --cask valkyrianlabs/tap/vaulthalla-desktop
```

To install the server on this Mac too, use the `valkyrianlabs/tap/vaulthalla` cask instead. See
[Install](/getting-started/installation).

### Open it

Open Vaulthalla from Applications. It is signed by Valkyrian Labs LLC and notarized by Apple, so it opens like any
other app. Vaulthalla also appears in the menu bar and, from the first launch on, opens at login.

### Pair with a node

1. Open a pairing window on the server: the web console's **Devices → Pair a device**, or `vh device pair`.
   A server on another machine must allow remote connections first (`vh device remote enable`).
2. In Desktop, choose **Add Node…** (⌘N), pick the server on this network or enter its address, and choose
   **Continue**, then **Pair**.
3. The Mac shows a six-digit code. Click the same code in the web console or in `vh device pair`.

**What you'll see:** "Paired with *server*", and the node appears in the sidebar. See
[Pair with a node](/getting-started/pairing).

:::

When the server runs on this Mac, Desktop sets it up at launch with no code: skip the last step.

## Next

| To | Read |
| --- | --- |
| Install with Homebrew, check the download, or set up updates | [Install](/getting-started/installation) |
| Pair a remote node, use a pairing link, or understand routes | [Pair with a node](/getting-started/pairing) |
| Show a vault in Finder | [Vaults in Finder](/finder) |
| Find your way around a node | [Working with nodes](/nodes) |
| Pair another Mac from this one | [Devices and approvals](/devices#pair-another-device) |
| Back up vault keys | [Recovery keys](/recovery-keys) |
| Fix something that doesn't work | [Troubleshooting](/troubleshooting) |
