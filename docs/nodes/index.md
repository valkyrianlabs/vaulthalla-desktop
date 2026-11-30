---
title: Working with nodes
navTitle: Nodes
description: The All Nodes dashboard and each node's sections in Vaulthalla Desktop, from Overview and Files to Cost, S3 Gateway and Devices, with links to the server documentation.
order: 30
status: published
tags:
  - nodes
  - administration
---

# Working with nodes

Each paired server is a node in the sidebar. Under it are the node's sections. Desktop shows a section only when the
node supports it, and an action only when your account may use it: the server decides, as it does for the web
console and `vh`. **Refresh** (⌘R) reloads what you're looking at. The **Node** menu jumps to **All Nodes** (⌘0) or
to a node (⌘1, ⌘2, …).

:::toc[On this page]{depth="2" theme="compact"}
:::

## All Nodes

A live dashboard over every paired node: fleet totals, a list of what needs attention across nodes, and one card per
node. Star a node (**Add to Favorites**) to list it first in the menu bar panel. Linked servers are managed here too:
see [Mirrored vaults](/mirrors).

## Overview

Health, storage and activity for the node, with pages for Runtime, Filesystem, Storage and Activity. Health
findings come from the server, most severe first. On a node that supports it, an account with the permission to
manage health can act on a finding:

- **Acknowledge** it;
- **Silence** it **For 1 Hour**, **For 24 Hours**, **For 7 Days** or **Until I Turn It Back On**, and **Turn Back
  On** later from the Silenced list;
- open the place the server names as its remedy.

The state is the server's, so every Mac and the web console agree. The Connection panel shows how this Mac reaches
the node, with **Test Connection** and an **Automatic tuning** switch for uploads. Server side:
[Web Console Workflows](https://vaulthalla.io/docs/server/web-console).

## Files

Browse vault files as a list or as icons, preview them with Quick Look, and drag files to and from Finder.
**Upload**, **New Folder**, **Rename**, **Download** and **Delete** work as in the web console. The **Transfers**
panel follows uploads and downloads; on servers 1.20 or later uploads resume after a dropped route, **Retry** or a
quit. **Recovery History…** lists a vault's snapshots and file versions: plan a restore, then run it. Server side:
[File Recovery](https://vaulthalla.io/docs/server/vaults/recovery).

## Vaults

The node's vaults with their storage backend, quota, encryption and key versions. **New Vault** creates one on a
local disk or on an S3 or R2 bucket, which Vaulthalla can create, adopt or bind by name, with a storage class.
Server side: [Vaults](https://vaulthalla.io/docs/server/vaults) and
[S3 And R2 Vaults](https://vaulthalla.io/docs/server/vaults/s3-r2-vaults).

## Credentials

Access keys for upstream S3 and R2 providers, which S3 vaults use to reach their bucket. **Add Credential…**,
**Edit…** and **Delete…**. The server never sends a secret back once it is saved. Server side:
[S3 And R2 Vaults](https://vaulthalla.io/docs/server/vaults/s3-r2-vaults).

## Shares

The node's share links. **New Share Link…** works like the web console: choose what to share, who can open it, what
people can do, a label and an expiry. **Rotate Link…** and **Revoke…** manage existing ones. Server side:
[Sharing](https://vaulthalla.io/docs/server/sharing).

## Access

Users, groups and roles, with an editor and an inspector for each. Server
side: [Users, Groups, And Roles](https://vaulthalla.io/docs/server/admin/users-groups-roles).

## Sync Conflicts

Files whose copy in the vault and copy in the S3 bucket diverged. **Compare** them, then choose **Keep Local** or
**Keep Remote**, one at a time or for a selection. Server side:
[Sync](https://vaulthalla.io/docs/server/vaults/sync).

## Cost

Storage and transfer cost by vault and backend, the ledger, cost alerts (**Acknowledge**) and budget policies
(**Edit Budget…**). Figures are the server's estimates, not provider invoices. Server side:
[Cost Control](https://vaulthalla.io/docs/server/cost-control).

## S3 Gateway

The node's S3-compatible endpoint: scoped keys with budgets (**Create Key…**; the secret is shown once), the buckets
it serves, and client setup. Server side: [S3 Gateway](https://vaulthalla.io/docs/server/s3-gateway).

## Recovery Keys

This node's vault keys and their 1Password backups. See [Recovery keys](/recovery-keys).

## Devices

Devices paired with the node, including this Mac.

- **This Mac** shows this Mac's device ID, where its key lives, and the server key Desktop pinned. **Rotate Key
  Now** makes a new key signed by the current one (Desktop also rotates it every 90 days on its own). **Unpair This
  Mac…** revokes this Mac on the node and deletes its key here. When this Mac's approval key there was made before
  Apple Watch approvals, **Allow Apple Watch Too…** replaces it, signed by the current key.
- **Pair a Device** approves Vaulthalla Desktop on another Mac by matching the code it shows. See
  [Pair another Mac](/getting-started/pairing#pair-another-mac-from-this-one).
- **Remote connections** (super admins): **Allow remote connections** switches the device listener between loopback
  only and all interfaces.

Server side: [Paired Devices](https://vaulthalla.io/docs/server/admin/devices).

## What Desktop does not replace

Desktop is a client of the node's own operations, not a second admin system. The web console remains the page share
recipients open, and the server's installation and HTTPS setup (`vh setup …`) stay with the `vh` CLI on the server.
