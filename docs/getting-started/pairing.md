---
title: Pair with a node
navTitle: Pairing
description: Pair Vaulthalla Desktop with the server on this Mac without a code, or with a remote node by matching a six-digit code, from the web console, the CLI or a pairing link.
order: 12
status: published
tags:
  - pairing
  - devices
  - remote
---

# Pair with a node

Pairing is how this Mac signs in to a Vaulthalla server. It gives the Mac its own key on that node, kept in the
Secure Enclave. No password is stored and no browser cookie is involved. A paired Mac acts as the Vaulthalla account
that approved it, with that account's permissions.

You pair once per node. Desktop then stays signed in across quits, restarts and reboots.

:::toc[On this page]{depth="2" theme="compact"}
:::

## This Mac's own server

When Vaulthalla Server is installed on the same Mac, Desktop sets it up by itself: at launch, or as soon as the
server appears while Desktop runs. There is no code to compare and nothing to click. Your macOS account is the
proof: Desktop runs the server's `vh` as you, and the node acts as the Vaulthalla user your macOS account is bound
to (`admin` for the person who installed the server).

This doesn't happen when:

- your macOS account isn't enrolled for `vh` on that server;
- you removed this Mac's server from Desktop before (Desktop leaves it removed);
- **Keep me signed in on this Mac** is off.

If you add the node by hand at a local address, the pairing sheet offers **Pair Using Vaulthalla on This Mac…**,
which does the same approval through `vh` after you agree.

## Pair with a remote node

A remote node has to accept devices from other machines first. Its device listener (port `36972`) listens on
loopback only until a super admin turns on remote connections:

```bash
vh device remote enable
```

In the web console that switch is **Allow remote connections** under **Devices → All devices → Remote connections**.
Desktop has the same switch on a node's **Devices** page, for super admins. See the server's
[Paired Devices](https://vaulthalla.io/docs/server/admin/devices) for firewall and listener details.

:::steps

### Open a pairing window on the node

Any signed-in user can pair a Mac to their own account. Either:

- in the web console, open **Devices** and click **Pair a device**; or
- on the server, run:

  ```bash
  vh device pair
  ```

The window stays open for 10 minutes.

### Add the node in Desktop

Choose **Add Node…** (⌘N). The **Add Node** sheet lists Vaulthalla servers it finds **On This Network**. Pick one,
or enter its host name or IP address under **Or Enter an Address**, for example `vh-storage.local:36972`. Without a
port Desktop uses `36972`. A name is optional. Choose **Continue**.

### Pair and compare the code

Choose **Pair**. The Mac shows a six-digit code, for example `482 913`. The web console's dialog, or `vh device pair`,
lists this Mac's request with three codes. Click the one the Mac shows. A wrong pick declines the request; start
again on the Mac for a new code.

### Done

Desktop says **Paired with** the server's name and connects with its own key, pinned to the server's key. The node
appears in the sidebar.

:::

:::callout[Compare the codes, every time]{variant="warning"}
The code is what proves this Mac is talking to the node and not to something in between. Never approve a request
you didn't start, and never pick a code the Mac isn't showing.
:::

A request lasts five minutes, and closing the pairing window ends it.

### If pairing doesn't finish

The pairing sheet says what went wrong:

::docs-table[Pairing messages]{kind="problems"}
| Symptom | Cause | Fix |
| --- | --- | --- |
| "Open a pairing window on *node* first" | No pairing window is open on the node. | Open one (web console **Devices → Pair a device**, or `vh device pair`), then try again. |
| "Can't reach *node*" | Nothing answered at the address. | Check the address, and that the node accepts devices from other machines (`vh device remote enable`). See [Troubleshooting](/troubleshooting#a-node-is-unreachable). |
| "Pairing was declined" | The request wasn't approved, or a wrong code was picked. | Try again for a new code. |
| "Pairing timed out" | The request expired (after five minutes) or the pairing window closed. | Try again for a new code. |
| "Update Vaulthalla Desktop to pair" or "Update Vaulthalla on *node* to pair" | The two don't share a protocol version. Nothing was requested. | Update the side the message names. |
| "The server already knows this Mac's key…" | Rare: even a new key was refused. | Try again. If it persists, revoke this Mac under **Devices** on the server and pair again. |

If Vaulthalla quits or crashes while the code is on screen and you approve it on the node anyway, nothing is lost:
the next launch finishes pairing on its own, or **Pair This Mac…** does without a new code. If the node revoked that
key meanwhile, **Pair This Mac…** makes a new key and shows a new code; you never have to remove the node. An attempt
interrupted under Vaulthalla 0.12.0 or earlier, which didn't record it, can't be finished this way: pairing makes a
new key, and the old one stays listed under **Devices** on the node until you revoke it there.

## Pairing links

On servers that advertise their addresses, the web console's **Pair a device** dialog offers **Open in Vaulthalla
Desktop**, a `vaulthalla://pair?…` link. Opening it fills in Add Node **From the Pairing Link** with addresses that
answer with the server's key, and the sheet says **The server's key checks out**. Pairing then refuses any other
server. The link only saves typing: you still compare the six-digit code.

## Pair another Mac from this one

Once this Mac is paired, it can approve Vaulthalla Desktop on another Mac with **Pair Another Device…**, on the
node's Overview or Devices section, with Touch ID, your Apple Watch or your Mac's password. The first time, choose
**Set Up Approvals on This Mac…** and approve it once in the node's web console (see
[Set up approvals on this Mac](/devices#set-up-approvals-on-this-mac)). A super admin can also pair a device into
another account. See [Pair another device](/devices#pair-another-device).

## How Desktop reaches a node

Each node advertises its addresses. Desktop uses the best one that proves the node's pinned key, in this order:

1. this Mac;
2. the local network;
3. a VPN;
4. the internet.

Bonjour (`_vaulthalla._tcp`) is the last resort. When a route drops, Desktop picks again and carries transfers over
to the new one. A node's **Overview** has a Connection panel with the route in use, its round trip, live throughput
and, when a better route wasn't used, why. **Test Connection** checks every address again.

## Staying signed in

**Keep me signed in on this Mac** (in the pairing sheet and in Settings › General) is on by default. Turn it off on a
Mac that isn't yours: quitting Vaulthalla or logging out of macOS then signs this Mac out of every node. See
[Signing out](/security#signing-out).
