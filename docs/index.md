---
title: Vaulthalla Desktop
navTitle: Home
description: The native macOS app for Vaulthalla servers. Pair once, then manage every node, browse files, show vaults in Finder, back up vault keys to 1Password and connect AI apps.
order: 1
status: published
tags:
  - overview
  - desktop
---

# Vaulthalla Desktop

Vaulthalla Desktop is the native Mac app for [Vaulthalla](https://vaulthalla.io/docs/server) servers. In the app each
server is a **node**. You pair your Mac with a node once, and from then on Desktop can:

- administer every paired node from one window, with a live dashboard across all of them;
- browse vault files, preview them with Quick Look and drag them to and from Finder;
- show the vaults you choose in Finder, with files that download when you open them;
- back up vault keys to your own 1Password and restore them from there;
- give Claude Code, Claude and Codex an MCP server that acts as your Vaulthalla account;
- watch your nodes from the menu bar and notify you when one needs you.

Desktop holds no business logic. Every action it offers is an operation the server authorizes, under the same
permissions as the web console and the `vh` CLI. The web console stays the browser surface, and the page people open
when you share a link with them.

:::toc[On this page]{depth="2" theme="compact"}
:::

## What you need

| | Requirement |
| --- | --- |
| Mac | Apple Silicon. Intel Macs are not supported. |
| macOS | macOS 27 or later. |
| Server | Vaulthalla Server 1.17.0 or later, on this Mac or another machine. Some features need newer servers (see below). |
| Account | A Vaulthalla account on each server. Desktop acts as that account, with its permissions. |

Features that depend on the server version:

| Feature | Server |
| --- | --- |
| Resumable uploads | 1.20 or later |
| Limiting what an AI app's own pairing can do | 1.23 or later |
| Linked servers and mirrored vaults | 1.27 or later |

An older node keeps working. Desktop shows what it can't do there instead of an error.

## Start here

:::cards{columns="3" cardTheme="muted"}

:::card[Install]{href="/getting-started/installation" linkScope="title" eyebrow="DMG or Homebrew"}
Download the signed DMG or install the Homebrew cask, alone or together with a server on the same Mac.
:::

:::card[Pair with a node]{href="/getting-started/pairing" linkScope="title" eyebrow="Six-digit code"}
Pair with this Mac's own server without a code, or with a remote node by matching a six-digit code.
:::

:::card[Show vaults in Finder]{href="/finder" linkScope="title" eyebrow="File Provider"}
Turn a vault on in Settings, allow Vaulthalla once in System Settings, and open files from Finder.
:::

:::

## Using Desktop

:::cards{columns="3" cardTheme="muted"}

:::card[Nodes]{href="/nodes" linkScope="title"}
All Nodes, and each node's Overview, Files, Vaults, Credentials, Shares, Access, Cost, S3 Gateway and Devices.
:::

:::card[Mirrored vaults]{href="/mirrors" linkScope="title"}
Link two servers, offer a vault to the other one, and switch, take over, detach or reconnect it.
:::

:::card[Recovery keys]{href="/recovery-keys" linkScope="title"}
Back up vault keys to your own 1Password, check what it holds, and restore keys to a node.
:::

:::card[AI apps]{href="/ai-apps" linkScope="title"}
Add the MCP bridge to Claude Code, Claude or Codex in one click and choose which nodes each app can use.
:::

:::card[Menu bar and notifications]{href="/menu-bar" linkScope="title"}
The status icon, the panel, notifications with actions, and running in the background.
:::

:::card[Security]{href="/security" linkScope="title"}
How pairing works, what Desktop keeps on your Mac, Touch ID for sensitive views, signing out and a lost Mac.
:::

:::

When something doesn't work, start with [Troubleshooting](/troubleshooting).

## What Desktop does not do

- It runs only on macOS. There is no Windows, Linux, iPhone or iPad client.
- It is not on the Mac App Store. It ships as a signed, notarized DMG and a Homebrew cask, and updates itself.
- It is a client, not a server. It doesn't store your vaults: install
  [Vaulthalla Server](https://vaulthalla.io/docs/server/getting-started/installation) for that, on this Mac or
  elsewhere.
- It adds no encryption of its own. Vaults are encrypted by the server. Desktop sees your files the way the web
  console does, over a mutually authenticated TLS connection to the server, so whoever runs the server can read what
  is on it.

Vaulthalla Desktop is free software under the GNU Affero General Public License, version 3 or later. Its source is at
[github.com/valkyrianlabs/vaulthalla-desktop](https://github.com/valkyrianlabs/vaulthalla-desktop).
