---
title: Security and trust
navTitle: Security
description: How Vaulthalla Desktop pairs and connects, what it keeps on your Mac, lockbox keys, the app lock and other identity checks on this Mac, identity checks on your nodes, signing out, and what to do about a lost Mac.
order: 80
status: published
tags:
  - security
  - pairing
  - devices
---

# Security and trust

Desktop is a client of your servers. It holds no storage or permission logic of its own and doesn't encrypt your
vaults: every action is an operation the server authorizes. What it adds is a strong identity for this Mac, a
connection that only the right server can answer, and, for [lockboxes](/lockboxes), a key on this Mac that the server
never sees.

:::toc[On this page]{depth="2" theme="compact"}
:::

## The trust model in plain words

- **This Mac has its own key on each node.** Pairing creates an ECDSA P-256 key in the Secure Enclave. The private
  key never leaves it, and using it needs no prompt, so connecting never asks you for anything. Desktop rotates the
  key every 90 days on its own; **Rotate Key Now** on a node's Devices page does it at once.
- **Both sides pin each other.** Desktop connects to the node's device listener (port `36972`) over TLS 1.3 with a
  certificate on both sides. Desktop accepts only the server key it pinned when it paired, and never consults the
  system's certificate authorities. A key the node hasn't paired can only ask to pair.
- **A person approves each pairing.** The Mac and the node each derive a six-digit code from both keys, with a
  commitment that stops a machine in the middle from choosing its own. The person approving picks the matching code
  among three. A wrong pick declines the request.
- **A device is its account.** A paired Mac acts as the Vaulthalla account that approved it, with that account's
  permissions. A device can be held to a narrower scope (AI apps' own pairings can), never a wider one, and a change
  to the account applies to the device on its next request.
- **Sensitive actions need a person.** A few actions, such as approving another device, also need your approval
  with a separate approval key (Touch ID, your Apple Watch or your Mac's password) or a passkey in the web console.
  Connecting, sync and file access never ask. See [Approvals](/devices#approvals-which-prompt-appears-when).

For the server side, including revocation and device approvals, see the server's
[Paired Devices](https://vaulthalla.io/docs/server/admin/devices).

## What Desktop keeps on this Mac

| What | Where |
| --- | --- |
| Device keys, one per node | The Secure Enclave, through the data protection keychain of your macOS account |
| Approval keys, one per node where approvals are set up | The Secure Enclave, like device keys |
| Lockbox keys, one per lockbox this Mac created and hasn't finished, with the exact request it sent | The Secure Enclave (every use asks for Touch ID or your Mac's password), through your account's keychain, this Mac only |
| Paired nodes: names, addresses, pinned server keys, this Mac's certificates | The app's own container for your macOS account |
| Settings, favorites, notification switches | The app's preferences |
| Files you open from Finder | `~/Library/CloudStorage/`, for vaults you show in Finder |

There is no password or token to steal: pairing is the sign-in. Each macOS account on a Mac has its own nodes and
keys and can't see another account's. Vault keys you back up go to your 1Password, not to Desktop. A lockbox's answers
are never stored: they exist only while the open sheet shows them, unless you save them to 1Password.

## What the server and Desktop can read

Vault encryption is the server's. Desktop sees your files the way the web console does, decrypted by the server and
sent over the mutually authenticated connection. That means:

- whoever runs the server can read what is on it;
- Desktop doesn't encrypt your files: the TLS connection protects them in transit to this Mac, and the server's vault
  encryption protects them at rest on the server;
- files Finder downloaded are plain files on this Mac, protected by your macOS account.

Lockboxes are the exception. The person you ask seals the answer in their browser to a key that exists only in this
Mac's Secure Enclave, so the server holds it but can't read it, and only this Mac can open it. See
[Only the Mac that created it can open it](/lockboxes#only-the-mac-that-created-it-can-open-it).

## Identity checks on this Mac

**Settings › Security** has three switches, all off by default. Each asks for Touch ID, your Apple Watch or your
Mac's password.

### When Vaulthalla opens

**Require an identity check when Vaulthalla opens** locks the app: every window and the menu bar panel show a lock
screen until you pass one check, which Vaulthalla asks for as soon as a window opens. Cancelling or failing leaves it
locked with an **Unlock…** button; it never quits, signs you out or unpairs anything. Turning the switch on or off
asks once too.

It locks again when:

- you quit Vaulthalla;
- you close its last window (it keeps running in the menu bar, and the panel shows **Locked** with no node details);
- Vaulthalla gets no keyboard or pointer use for the idle period: **Lock when idle for** offers 1, 5, 10 (the
  default), 15, 30 or 60 minutes, or Never;
- the screen locks, the Mac sleeps or you switch users;
- you choose **Lock Vaulthalla** in the Vaulthalla menu (⌃⌘L) or **Lock Now** in Settings › Security.

### Sensitive views

**Ask before showing Recovery Keys, Credentials and Access** makes those views (and Lockboxes) ask before they show,
and lock again when the screen locks, the Mac sleeps or you switch users. While the app lock is on and unlocked, they
don't ask a second time. Turning it off asks first.

### AI apps

**Pause AI apps while Vaulthalla is locked** works with the app lock: while Vaulthalla is locked, and while it isn't
running, the bridge it gives AI apps answers every tool with "Vaulthalla Desktop is locked. Unlock it to let AI apps
work." See [AI apps](/ai-apps#while-vaulthalla-is-locked).

### What these checks do not do

The checks guard this app on this Mac. They are a barrier for a person at your unlocked Mac, not for software:

- Files already in Finder stay readable to anything running as your macOS user, locked or not.
- Connections, sync, key backups and Finder keep working while Vaulthalla is locked, and notifications still appear.
- An AI app's own pairing is a device on your nodes. Pausing stops Vaulthalla's bridge, not a device. To stop one
  for good, revoke it under **Devices**.
- Nothing here changes what the node allows. The barrier for agents is the node's own identity check on a vault or a
  node (next section).

## Identity checks on your nodes

A vault can ask a person to prove again who they are before its files open, and a node can ask that for every vault.
Both are off by default and need the next Vaulthalla release on the node; Desktop shows nothing for them on an older
node.

- **A vault:** on the node's **Vaults** page, select the vault and choose **Identity Check Settings…** in the
  inspector. Turn on **Require an identity check**. **Allow the S3 gateway** and **Allow share links** are separate
  exceptions, each with a warning: neither can ask a person, so a protected vault refuses them unless you allow them.
  The sheet lists what turning it on cuts off, and afterwards what it did cut off (gateway keys, share links).
- **Every vault on a node:** **Vaults › Identity Checks** (super admins) has **Protect every vault** and how long one
  check lasts unused: 1 minute to 24 hours, 10 minutes by default.

On this Mac the check is this Mac's approval key: one Touch ID, Apple Watch or password prompt, set up inline the
first time if the node takes it (otherwise **Set Up Approvals on This Mac…** on the node's Devices › This Mac). One
check opens every protected vault on that node until it goes unused for the idle period, and it covers Finder too.
Protected vaults show **Locked** or **Unlocked for N more minutes** in the vault list, the inspector and Files, with
**Unlock…** and **Lock Now**. Opening a locked vault in Files shows the check in place of its files; Vaulthalla never
asks while it is locked itself or not in front. Cancelling keeps the vault locked and says so quietly; it never signs
you out or unpairs anything. Five wrong answers within 15 minutes pause checks for 15 minutes, and Desktop shows the
wait.

With **Require an identity check when Vaulthalla opens** on, unlocking Vaulthalla also answers every connected node
that has a protected vault, with that one prompt, so switching between protected vaults doesn't ask again. When
Vaulthalla locks, it ends the check on every node.

In Finder, a protected vault that hasn't been unlocked doesn't look broken: Finder says it needs you to sign in and
offers to open Vaulthalla, which runs the check, and the vault comes back once it passed. Files Finder already
downloaded stay on this Mac: Vaulthalla doesn't remove them when it locks or the check lapses.

### What each gate stops

| Gate | Stops | Doesn't stop |
| --- | --- | --- |
| Vault or node identity check (on the node) | Every agent, however it connects (Vaulthalla's AI bridge, an AI app's own pairing, the node's `/mcp`, `vh mcp`): the node refuses it and never asks it to verify. FUSE hides the vault. The S3 gateway and share links unless the vault allows them. | Files already downloaded to Finder on a Mac. An exception you allowed. |
| Vaulthalla's lock (this Mac) | This app's windows and menu bar panel; with **Pause AI apps**, Vaulthalla's AI bridge on this Mac. | Finder, sync, an AI app's own pairing, the node, other Macs. |
| Sensitive views (this Mac) | A glance at Recovery Keys, Credentials, Lockboxes and Access. | Anything else in the app, or any agent. |

How much a gate keeps an agent out depends on what the agent can reach. Protecting the vault on the node, allowing
neither exception, and keeping its files out of Finder on Macs where agents run is the strongest setup. An agent that
holds an S3 key reaching a vault that allows the gateway, or that runs as you on a Mac where Finder downloaded the
vault's files, isn't stopped by any of these. The S3 Gateway page warns wherever a key or bucket reaches a protected
vault.

## Signing out

- **Sign Out…** in Settings › General signs this Mac out of every node at once: each node is asked to revoke this
  Mac, its vaults are removed from Finder (with downloaded copies and unsynced edits), and every key is deleted.
  Pair again to sign back in.
- **Keep me signed in on this Mac** off makes quitting Vaulthalla or logging out of macOS do the same. Use it on a
  Mac that isn't yours. If Vaulthalla was force quit or crashed with the switch off, it signs out at the next launch.
- **Unpair This Mac…** on one node's Devices page does it for that node only.

If a node couldn't be told, Desktop names it. Its device row can't be used (the key is gone), and you can revoke it
there under **Devices** in the web console.

## A lost or stolen Mac

From another device, revoke the lost Mac on each node: in the web console under **Devices**, or on the server:

```bash
vh device list
vh device revoke <device id or number>
```

Revoking is final. The Mac's open connections close at once and its key is never accepted again. AI apps that had
their own pairing on that Mac are separate devices: revoke them too, they are listed by name. Files that Mac had
already downloaded can't be revoked after the fact.

## What Desktop does not do

- It doesn't encrypt a node's vaults or hold their keys: the node does. The exception is Desktop-held vaults, which are
  off by default (`cloud.desktopVaults.enabled`): Desktop encrypts those itself and holds their vault keys and bucket
  keys (for a vault in your own bucket, the key you made for that bucket). It keeps no copy of such a vault's recovery
  kit: the kit is only where you saved it (a file, or 1Password). Linked to Vaulthalla Cloud, it also holds a Cloud link key and your account's holder key. Besides those, its
  own device and approval keys, and the lockbox keys described above, it holds no keys.
- It doesn't run in the Mac App Store sandbox. The app is signed with Developer ID, notarized and runs with the
  hardened runtime; its Finder extension is sandboxed.
- It never sends a problem report on its own. A report stays on the Mac until you save it or copy its summary.
