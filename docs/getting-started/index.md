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

Choose **Add Node…** (⌘N), pick a server on this network or enter its address, and choose **Pair**. Open a pairing
window on the server (the web console's **Devices → Pair a device**, or `vh device pair`) and click the code your
Mac shows. See [Pair with a node](/getting-started/pairing).

:::

When the server runs on this Mac, Desktop sets it up at launch with no code: skip the last step.

## Next

:::cards{columns="2" cardTheme="muted"}

:::card[Install]{href="/getting-started/installation" linkScope="title"}
The DMG, the Homebrew casks, requirements, the first launch and updates.
:::

:::card[Pair with a node]{href="/getting-started/pairing" linkScope="title"}
This Mac's own server, remote nodes, pairing links and how Desktop picks a route.
:::

:::

Once a node is paired, it appears in the sidebar with its own sections (see [Nodes](/nodes)), and
[Settings › Finder](/finder) can show its vaults in Finder.
