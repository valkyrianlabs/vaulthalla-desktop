---
title: Vaulthalla Desktop
navTitle: Home
description: The native macOS app for Vaulthalla servers. Pair once, then manage every node, browse files, show vaults in Finder, back up vault keys to 1Password, ask people for secrets with lockboxes and connect AI apps.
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
- browse vault files as icons, a list, columns or a gallery, preview them with Quick Look and drag them to and from
  Finder;
- show the vaults you choose in Finder, with files that download when you open them;
- back up vault keys to your own 1Password and restore them from there;
- ask someone for a password or key with a one-time lockbox link that only this Mac can open, and save the answer to
  1Password;
- give Claude Code, Claude and Codex an MCP server that acts as your Vaulthalla account;
- watch your nodes from the menu bar, notify you when one needs you, and let you acknowledge or silence what it reports;
- pair your other Macs, link two servers and mirror vaults between them.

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
| Acknowledging and silencing health findings, reconnecting a mirror | 1.28 or later |
| Pairing another device from Desktop, key-backup grants | Newer than 1.28.1 |
| Lockboxes | 1.30 or later |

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

## Find what you need

| I want to | Where in the app | Read |
| --- | --- | --- |
| See how all my servers are doing | **Home** or **All Nodes**, or the menu bar icon | [Working with nodes](/nodes), [Menu bar](/menu-bar) |
| Deal with a warning a server reports | The finding's menu on Overview, Home, All Nodes or the menu bar panel | [Health findings](/health) |
| Browse or share files | A node's **Files** and **Shares** | [Working with nodes](/nodes) |
| Open vault files from Finder | **Settings › Finder** | [Vaults in Finder](/finder) |
| Pair another Mac | **Pair Another Device…** on a node's Overview or Devices | [Devices and approvals](/devices) |
| Back up vault keys | **Recovery Keys**, **Settings › 1Password** | [Recovery keys](/recovery-keys) |
| Ask someone for a password or key | A node's **Lockboxes** | [Lockboxes](/lockboxes) |
| Keep a vault on two servers | **All Nodes › Link Servers…**, then a node's **Mirrored Vaults** | [Linked servers](/linked-servers), [Mirrored vaults](/mirrors) |
| Let Claude or Codex manage my servers | **Settings › Agents** | [AI apps](/ai-apps) |
| Start Vaulthalla at login, or change notifications | **Settings › General**, **Settings › Notifications** | [Menu bar](/menu-bar) |
| Sign out | **Settings › General** | [Security](/security#signing-out) |
| Lock the app, or ask for Touch ID before sensitive views and protected vaults | **Settings › Security** | [Security](/security#identity-checks-on-this-mac) |
| Report or fix a problem | **Help › Report a Problem…** | [Troubleshooting](/troubleshooting) |

## All pages

:::cards{columns="3" cardTheme="muted"}

:::card[Nodes]{href="/nodes" linkScope="title"}
Home, All Nodes, and each node's sections, with keyboard shortcuts.
:::

:::card[Health findings]{href="/health" linkScope="title"}
What a node reports about itself, and how to acknowledge, silence and act on it.
:::

:::card[Devices and approvals]{href="/devices" linkScope="title"}
This Mac's pairing, pairing another device, which approval prompt appears when, remote connections.
:::

:::card[Linked servers]{href="/linked-servers" linkScope="title"}
Link two servers as a handshake approved on both sides.
:::

:::card[Mirrored vaults]{href="/mirrors" linkScope="title"}
Offer a vault to a linked server, read each state, act on it, and reconnect a pair.
:::

:::card[Recovery keys]{href="/recovery-keys" linkScope="title"}
Back up vault keys to your own 1Password, see this Mac's key backup, and restore keys.
:::

:::card[Lockboxes]{href="/lockboxes" linkScope="title"}
Ask someone for a secret with a one-time link, open it with Touch ID, save it to 1Password.
:::

:::card[AI apps]{href="/ai-apps" linkScope="title"}
Add the MCP bridge to Claude Code, Claude or Codex and choose what each app can do.
:::

:::card[Menu bar and notifications]{href="/menu-bar" linkScope="title"}
The status icon, the panel, notifications, open at login and running in the background.
:::

:::card[Security]{href="/security" linkScope="title"}
How pairing works, what Desktop keeps on your Mac, Touch ID, signing out and a lost Mac.
:::

:::card[Troubleshooting]{href="/troubleshooting" linkScope="title"}
Symptoms with their cause and fix, problem reports, and uninstalling.
:::

:::card[Glossary]{href="/glossary" linkScope="title"}
The words the app uses, in one place.
:::

:::card[Getting started]{href="/getting-started" linkScope="title"}
Install, open and pair, in three steps.
:::

:::

## What Desktop does not do

- It runs only on macOS. There is no Windows, Linux, iPhone or iPad client.
- It is not on the Mac App Store. It ships as a signed, notarized DMG and a Homebrew cask, and updates itself.
- It is a client, not a server. It doesn't store your vaults: install
  [Vaulthalla Server](https://vaulthalla.io/docs/server/getting-started/installation) for that, on this Mac or
  elsewhere.
- It doesn't encrypt your vaults. Vaults are encrypted by the server. Desktop sees your files the way the web
  console does, over a mutually authenticated TLS connection to the server, so whoever runs the server can read what
  is on it. The one thing Desktop holds a key for is a [lockbox](/lockboxes) it created: the answer is sealed to a key
  in this Mac's Secure Enclave, and the server can't read it.

Vaulthalla Desktop is free software under the GNU Affero General Public License, version 3 or later. Its source is at
[github.com/valkyrianlabs/vaulthalla-desktop](https://github.com/valkyrianlabs/vaulthalla-desktop).
