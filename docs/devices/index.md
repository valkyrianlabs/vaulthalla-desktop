---
title: Devices and approvals
navTitle: Devices
description: See how this Mac is paired with each node, pair another device from Vaulthalla Desktop, learn which approval prompt appears when, and manage devices and remote connections.
order: 35
status: published
tags:
  - devices
  - pairing
  - approvals
  - touch-id
---

# Devices and approvals

Every Mac paired with a node is a **device** on that node. A device acts as the Vaulthalla account that paired it,
with that account's permissions, and nothing more. This page covers this Mac's own pairing, pairing another device
from Desktop, the approval prompts you may see, and the node's device lists.

To pair this Mac with a node in the first place, see [Pair with a node](/getting-started/pairing).

:::toc[On this page]{depth="2" theme="compact"}
:::

## This Mac on a node

A node's **Overview** has a **Devices** panel: how many devices are paired with your account there, and
**Pair Another Device…**.

The node's **Devices** section starts with **This Mac**:

| Field or button | What it is |
| --- | --- |
| Device ID | This Mac's id on the node. The copy button copies all of it. |
| Server key | The node's key that Desktop pinned when it paired. Desktop talks to no other key. |
| Next server key | Shown only when the node announced it will switch to a new key. Desktop follows it on its own. |
| **Rotate Key Now** | Makes a new key for this Mac, signed by the current one. The node switches to it on the next connection; nothing else changes. Desktop also does this every 90 days. |
| **Set Up Approvals on This Mac…** | Shown only when this Mac has no approval key on the node yet. See [Set up approvals on this Mac](#set-up-approvals-on-this-mac). |
| **Allow Apple Watch Too…** | Shown only when this Mac's approval key on the node accepts just Touch ID or your Mac's password. See [Allow Apple Watch Too](#allow-apple-watch-too). |
| **Unpair This Mac…** | This Mac loses access to the node now and its key is deleted here. The node never accepts that key again; to use the node from this Mac, pair again. |

## Pair another device

A Mac already paired with a node can approve Vaulthalla Desktop on another Mac, with the same account. You don't need
the web console or a terminal on the server.

:::steps

### On this Mac: open a pairing window

Select the node and choose **Pair Another Device…** in the Overview's **Devices** panel, or in the **Devices**
section. The node opens a pairing window. The sheet shows the server's address, a pairing link and how long the
window stays open.

### On the other Mac: ask to pair

Open Vaulthalla Desktop there, choose **Add Node…** and enter the server address the sheet shows, then choose
**Pair**. Or copy the `vaulthalla://pair` link from the sheet and open it on the other Mac: it fills in the server and
its key. The other Mac shows a six-digit code.

### On this Mac: check the request

The request appears with the device's name, platform, address and key fingerprint, and a line saying what it will be
allowed to do (see the table below). Check that the name and fingerprint are the other Mac's.

### Click the code it shows

The sheet asks "Which code does *device* show?" with three codes. Click the one on the other Mac's screen, then
approve with Touch ID, your Apple Watch or your Mac's password.

:::

**What you'll see:** "Paired", with the device's name and account, and "It finishes connecting on its own." The new
Mac appears in the node's device list.

- A wrong code declines the request: "That code didn't match, so the request from *device* was declined." Start
  pairing again on that device for a new code.
- **Decline** turns down a request you didn't expect. Never approve a request you didn't start.
- Closing the sheet closes the pairing window, and requests that weren't approved expire with it.
- While the window is open, each request also appears under **Waiting on you** in the menu bar panel, as
  "*device* asks to pair with *node*". Clicking it brings the Pair Another Device sheet forward.
- If remote connections are off on the node, only Desktop on the server itself can pair. A super admin turns them on
  in [Remote connections](#remote-connections).

### Pair a device into another account

A super admin can pair the new device into someone else's account. The sheet then has **Pair into**, listing the
accounts that can sign in, with yours first. Choosing another account closes the window and opens a new one for that
account; start pairing again on the other Mac.

The new device belongs to that account: it acts as that account, with that account's permissions, never yours. The
request says so before you approve, and the node's audit trail names both of you. The node offers this only to a super
admin on a Mac paired directly, with full access.

### What the new device can do

Before you approve, each request says "*device* will act as *account* on *node*, with *account*'s permissions", and
which kind of device it will be:

| The request says | The new device can |
| --- | --- |
| Full device | Do anything the account can. |
| Scoped device: read only | List and read. The node refuses anything that changes data. |
| Scoped device: read and change | Also create, edit and move. The node refuses destructive commands. |
| Scoped device: everything | Do anything the account can, destructive commands included. Those still wait for an approval. |
| Scoped device: read only, through Vaulthalla Cloud | Only read, because it asks through Vaulthalla Cloud. |

The request also says whether the device **brings its own approval key**. With one, it can confirm sensitive changes
on its own owner's prompt. Without one, sensitive changes made from it wait for an approval in the node's web console.

### When Pair Another Device isn't offered

The button appears only where the node lets this Mac pair devices. Otherwise Desktop says why:

| Desktop says | Why | What to do |
| --- | --- | --- |
| *node* runs a Vaulthalla that can't pair devices from Desktop | The server predates pairing from Desktop (newer than 1.28.1 needed). | Update Vaulthalla on the node, or pair from its web console. |
| The account this Mac acts as on *node* can't pair devices | The account is inactive or system-only. | Use an account that can sign in. |
| This Mac's pairing with *node* is limited | This Mac's own pairing has a scope, so it can't pair other devices. | Pair from a Mac with a full pairing, or from the web console. |

## Approvals: which prompt appears when

A paired Mac proves which device is connecting, never that a person is there. A few actions also need a person's
approval. This table lists every prompt Desktop can lead to:

| When | Who asks | How you approve |
| --- | --- | --- |
| You approve another device in **Pair Another Device…** | This Mac's approval key | Touch ID, your Apple Watch (double-click its side button) or your Mac's password. An older key: Touch ID or the password. |
| You let an AI app's own pairing do more, in **Settings › Agents** | This Mac's approval key | The same as above. |
| You back up vault keys and the node's [key-backup grant](/recovery-keys#key-backup-from-this-mac) doesn't cover them all yet | This Mac's approval key | The same as above, once per node for the whole backup. None when every vault is covered. |
| You give a local vault its first bucket, resume that or stop it ([Give a local vault a bucket](/nodes#give-a-local-vault-a-bucket)), add another bucket, remove one, or keep one that is being removed ([A vault in several buckets](/nodes#a-vault-in-several-buckets)) | This Mac's approval key | The same as above, once for each. Looking at the costs or the report asks for nothing. |
| You choose **Set Up Approvals on This Mac…** | The node's web console | A passkey in the web console, once. |
| You choose **Allow Apple Watch Too…** | This Mac's current approval key | Touch ID or your Mac's password, once. |
| You open Recovery Keys, Credentials or Access with the [Touch ID setting](/security#sensitive-views) on | Vaulthalla | Touch ID, or your Mac's password where there is no Touch ID. |
| Desktop reads or writes your 1Password ([Recovery keys](/recovery-keys)) | The 1Password app | 1Password's own prompt, usually Touch ID. |
| A node wants an approval this Mac's key can't give | The node's web console | A passkey in the web console. Desktop shows the node's message and "This Mac can't give that approval." |
| An AI app runs a destructive command | The AI app | Your answer in the conversation. See [AI apps](/ai-apps#confirmations). |

The **approval key** is a second key Desktop keeps in the Secure Enclave, separate from the key that signs this Mac
in. The node only ever receives a signature, for one action and one target at a time.

### Set up approvals on this Mac

Approving from Desktop needs this Mac's approval key on that node. Without one, **Pair Another Device…** says "This
Mac has no approval key on *node* yet", and both it and the node's **Devices › This Mac** offer **Set Up Approvals on
This Mac…**. You need the node's web console once, signed in as your account.

:::steps

### Choose Set Up Approvals on This Mac…

Desktop makes a new approval key in this Mac's Secure Enclave and asks the node to register it, then says what to
approve: "Approve “Register this Mac's approval key” in *node*'s web console."

### Approve it in the web console

Open the node's web console and approve **Register this Mac's approval key** with your passkey. Desktop is waiting and
finishes on its own.

:::

**What you'll see:** "Done. Approvals on this Mac for *node* now ask for Touch ID, your Apple Watch or your Mac's
password." The offer goes away, and Pair Another Device says what clicking a code will ask for. The key is kept only
once the node has taken it.

| You see | Meaning |
| --- | --- |
| The approval in *node*'s web console was denied (or expired), so nothing was set up. | Nobody approved it in time, or it was turned down. Choose **Set Up Approvals on This Mac…** again. |
| *node* didn't take this Mac's approval key: *reason* | The node refused, in its words. Nothing was kept here. |
| The button is dimmed | The node isn't connected, or another Vaulthalla process manages this Mac's keys. |

### Allow Apple Watch Too

Approval keys made before Apple Watch approval accept only Touch ID or your Mac's password. Where that is the case,
the node's **Devices › This Mac** and the Pair Another Device sheet say "This Mac's approval key on *node* asks for
Touch ID or your Mac's password." with **Allow Apple Watch Too…**.

It makes a new approval key that also accepts Apple Watch and asks the node to take it. You confirm the change once,
with the current key: Touch ID or your password. The current key stays in use until the node takes the new one.

| You see | Meaning |
| --- | --- |
| Done. Approvals on this Mac for *node* can now be given with Apple Watch as well as Touch ID or your password. | The node took the new key. |
| *node* kept the current key: *reason* | The node refused. Approvals still ask for Touch ID or your Mac's password. |
| *node* didn't answer after you confirmed. | The current key stays in use. Try again to find out whether the node took the new one. |
| *node*'s request didn't name this Mac and these keys, so nothing was signed. | Desktop checked the node's request, found it wrong, and signed nothing. The current key stays in use. |
| Approve "Register this Mac's approval key" in *node*'s web console. | The node has no approval key for this Mac yet and wants a person to confirm one in its web console. |

## The device lists

A node's **Devices** section lists:

- **Your Devices**: the devices paired with the account this Mac acts as, with app version, last seen, last address
  and device id.
- **All Devices** (super admins): every user's devices, with their owner.
- **AI apps on this Mac** that have their own pairing appear as devices of their own, acting as the same account
  (see [AI apps](/ai-apps#pairings-and-scopes)).

Filter the list, or **Show revoked** to see revoked devices. Each row's menu has:

- **Rename…**: the name shows in this list, in `vh device list` and in audit lines.
- **Revoke…**: the device loses access at once and must pair again. Its open connections close now, and its key is
  never accepted again.

## Remote connections

Super admins see **Remote connections** in the node's **Devices** section. **Allow remote connections** decides
whether Vaulthalla Desktop on other machines can reach the node to pair and connect:

| | What happens |
| --- | --- |
| On | Macs on your network can pair and reconnect over the device listener's port (`36972` by default). Every connection still needs a paired key, but keep that port reachable only from networks you trust. |
| Off | Only this machine can pair and connect. Devices connected from other machines disconnect now, this Mac too if it is one of them, and reconnect when you turn it back on. |

Both directions ask first. The same switch is in the web console under **Devices → All devices → Remote
connections**, and on the server as `vh device remote enable`. See the server's
[Paired Devices](https://vaulthalla.io/docs/server/admin/devices).

## If it doesn't work

::docs-table[Device problems]{kind="problems"}
| Symptom | Cause | Fix |
| --- | --- | --- |
| "Another pairing window is open" | Someone is pairing a device or a server on the node. Only one window can be open at a time. | Try again when they're done. |
| The other Mac can't reach the node | Remote connections are off, or a firewall blocks the device port. | Turn on **Allow remote connections**, and check that port `36972` is reachable. |
| "The pairing window closed" | The window timed out or was closed elsewhere. | **Open Again**, then start pairing again on the other Mac. |
| "The request from *device* expired before it was decided" | It waited too long. | Start pairing again on that device. |
| "This Mac has no approval key on *node* yet" | Approvals aren't set up on this Mac for that node. | Choose **Set Up Approvals on This Mac…**. See [Set up approvals on this Mac](#set-up-approvals-on-this-mac). |

AI apps can never pair or approve devices through Desktop.
