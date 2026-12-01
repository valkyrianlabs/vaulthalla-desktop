---
title: Security and trust
navTitle: Security
description: How Vaulthalla Desktop pairs and connects, what it keeps on your Mac, lockbox keys, Touch ID for sensitive views, signing out, and what to do about a lost Mac.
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

## Touch ID for sensitive views

**Settings › General › Security** has **Ask for Touch ID before showing Recovery Keys, Credentials and Access**. It
is off by default. When on, those views ask for Touch ID or the Mac's password, and lock again when the screen
locks, the Mac sleeps or you switch users. It guards views only: connections, key backups and Finder never wait for
it.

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

- It doesn't encrypt vaults itself or hold their keys. The only keys it holds besides its own device and approval keys
  are the lockbox keys described above.
- It doesn't run in the Mac App Store sandbox. The app is signed with Developer ID, notarized and runs with the
  hardened runtime; its Finder extension is sandboxed.
- It never sends a problem report on its own. A report stays on the Mac until you save it or copy its summary.
