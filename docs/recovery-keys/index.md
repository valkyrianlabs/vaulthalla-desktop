---
title: Back up vault keys to 1Password
navTitle: Recovery keys
description: Back up every vault's encryption keys to your own 1Password with Vaulthalla Desktop, read each vault's backup status, see and stop this Mac's key-backup grant, and verify, export or restore keys to a node.
order: 50
status: published
tags:
  - keys
  - 1password
  - recovery
---

# Back up vault keys to 1Password

Every Vaulthalla vault is encrypted with its own key, and a vault whose key is lost can't be read again. Desktop can
back up vault keys to **your own 1Password**, keep every key version the vault's files still need, and put them back
on a node when it needs them. It needs no account with Valkyrian Labs.

Keys go from the node to 1Password over this Mac's paired connection. Desktop keeps no copy, and the key bytes never
appear in a command line, a file Desktop writes on its own, a log or an AI app.

:::toc[On this page]{depth="2" theme="compact"}
:::

## Set it up

:::steps

### Allow other apps in 1Password

Install the 1Password app on this Mac and sign in. In 1Password, open **Settings › Developer** and turn on
**Integrate with other apps**. Desktop talks to the 1Password app directly: no 1Password CLI, service account or
token is involved.

### Choose your account in Vaulthalla

Open Vaulthalla's **Settings › 1Password** (or **Set Up 1Password…** on Recovery Keys). Enter the account's name
exactly as it appears at the top of 1Password's sidebar, and the 1Password vault to use (`Vaulthalla` by default; it
is created on the first backup if it doesn't exist). Choose **Check**, and approve with Touch ID when 1Password asks.

### Back up

Open **Recovery Keys** in the sidebar for every node, or a node's own **Recovery Keys** section. Choose **Back Up
Now** on a vault, or **Back up vault keys** to back up every vault there that isn't fully backed up.

:::

Turn on **Notify me when vault keys need backup** in Settings › 1Password to be told when vault keys need backup. Vaulthalla checks every paired node every 5 minutes while it runs. Keys themselves only
move when you back up or restore.

Your account needs the server's encryption-key permissions: View to see a vault's key status, Export to back it up.
See the server's [Secrets And Key Export](https://vaulthalla.io/docs/server/vaults/secrets-and-key-export).

## What 1Password holds

One item per vault, titled `Vaulthalla · <vault> · <node>`, in the chosen 1Password vault. It holds the
current key, every earlier key version the vault still needs, each version's key check, and the node's attestation
for it: a public signature that proves the key belonged to that vault and reveals nothing about it. A version is
never overwritten, and none is removed while a node still needs it. Desktop finds the item by the node's and
vault's ids, so renaming either is safe.

### Vaults on more than one node

A vault that one of your servers mirrors to another keeps **one** item, the one for the server that holds the original
(its core). When both servers are paired with this Mac, backing up the mirror adds a **Mirror on *node*** section to that
item: the mirror's own vault id, key checks and attestations. The keys themselves are stored once. Each server still
has its own row on Recovery Keys, its own key-backup grant and its own record of the backup, and the mirror restores
from that item even when the original server is gone.

Only the original server's own backups put keys in that item. A backup run does the original before its mirrors, so
usually that is all there is. When a mirror holds a key the item doesn't have yet (the original hasn't been backed up
since its last key change, or isn't connected), the mirror's backup goes to an item of its own, as it did before, and
nothing waits for the original. Once the original has backed that key up too, the mirror's next backup records its own
item in the vault's item. A restore takes each key the server needs from whichever of these items holds it.

Desktop treats two copies as the same vault only when the servers themselves say so: the same vault id across
servers, every key of the mirror delivered by the original over their link, and each server listing the other as its
mirror or original. Seeing that needs a super admin's sign-in on both servers. Anything less keeps a separate item for
each copy, and the row says why under the vault's name: a detached or diverged copy, a copy that made or recovered keys
of its own, a server that doesn't report where its keys came from, or a vault on a server this Mac isn't paired with.
Vaults that share only a name or a number are never combined.

Items an earlier version of Desktop made for a mirror on its own stay where they are. Once the vault's item holds
every key such an item holds, the mirror's next backup records it in the vault's item, after checking that both hold
the same keys. The mirror's inspector then says the older item is covered, and you can archive it in 1Password once
you've checked its notes. An older item with keys the vault's item doesn't hold (from before a key change the original
never backed up, for example) is a separate older backup: the inspector says so, Desktop leaves it as it is, and the
mirror backs up normally. Desktop never archives or deletes an item. If the two hold different keys for the same
version, nothing is changed, that mirror isn't backed up, and the inspector asks you to check both items.

### This Mac's own vaults

With vaults kept by this Mac turned on, Recovery Keys also lists them under **This Mac**, each with how it can be
recovered without this Mac: covered by your account recovery key, by another recipient, or not yet. The list is this
Mac's own, so it shows without Vaulthalla Cloud too; whether your recovery key covers a vault shows once this Mac is
linked ("Not checked" until then). Their keys are made and kept on this Mac and recovered through your account
recovery key (**Vaulthalla Cloud › Recovery Key**), not 1Password; **This Mac's Vaults** and **Recovery Key…** open
where you manage them (**Recovery Key…** while the Vaulthalla Cloud section shows).

A vault you make in **This Mac › Vaults › New Vault…** in your own bucket needs no Vaulthalla Cloud account. It gets a
**recovery kit** of its own: a small document holding a recovery code for that vault alone. With the kit and the bucket,
**This Mac › Vaults › Recover a Vault…** brings the vault back on any Mac, even if the Mac that made it is gone; anyone
with both can read the vault, so keep the kit to yourself. If 1Password is set up here (Settings › 1Password), Desktop
offers to save the kit there, as its own item **Vaulthalla recovery kit · *vault*** in your Vaulthalla vault; otherwise,
or if you'd rather, you save it as a file. A kit file isn't encrypted: keep it like a password. If you save it on this
Mac's own disk, Desktop says that copy is lost with this Mac unless the folder is synced or backed up elsewhere, and asks
you to confirm before it goes on. Either way Desktop reads the kit back from where you saved it and checks it opens the
vault before the vault is made. Desktop keeps no copy: if this Mac and the kit are both lost, nobody can open the vault.
The kit item is separate from key backups: backing up keys never reads or changes it. Under **This Mac** such a vault
shows **Recovery kit**, saved in 1Password or by you, once its key is in your bucket; until its creation has finished
there it shows **Not covered yet**.

## Backup status

| Status | Meaning |
| --- | --- |
| **Backed up** | 1Password holds the node's current key version with the same key check, and every older version still needed. |
| **Needs backup** | Never backed up, or the key rotated to a version that isn't in 1Password yet. |
| **Rotating** | A key rotation is under way. The old key stays in the item meanwhile; back up once it finishes. |
| **Mismatch** | 1Password and the node disagree about a key. Desktop never resolves this on its own. |
| **Key unavailable** | The node can't use the vault's key, so the vault doesn't run. Restore it from 1Password. |
| **Unknown** | The node didn't answer. Never shown as backed up. |

States come from each node's record until you choose **Check 1Password**, which compares them with what 1Password
actually holds, by key check. No key leaves 1Password for that comparison.

## Key backup from this Mac

A node lets one paired Mac back up the keys of the vaults it names to 1Password without asking. That permission is
the Mac's **key-backup grant**. Grants need a Vaulthalla newer than 1.28.1 on the node.

You don't turn it on anywhere. When a backup includes vaults the grant doesn't name yet (or this Mac has no grant on
the node), Desktop asks once on this Mac, with Touch ID, your Apple Watch or your Mac's password, and the node adds them
all to the grant in one step. The vaults then back up, and later backups of them ask for nothing. That is one prompt
per node per backup, and none when every vault is already covered.

This Mac needs an approval key on the node to answer that prompt. If it has none, the backup sets one up first. A node
that doesn't take a key that way says "*node* needs this Mac's approval key first" and backs up nothing that needs
one. Update Vaulthalla on the node, or choose **Set Up Approvals on This Mac…** on the node's **Devices › This Mac**
and approve it once in its web console, then back up again.

If you cancel the prompt, that node's vaults read **Cancelled** and nothing is sent or written for them.

Each node's **Overview** has a **Key Backup From This Mac** panel:

| Line | What it says |
| --- | --- |
| Vaults | The vaults this Mac backs up keys for, by name. |
| From | Where the grant came from: approved on this Mac, turned on in the web console, or carried over when Vaulthalla on the node was upgraded. |
| Since, Confirmed, Last used | When the grant was made, last confirmed, and last used for a backup. |
| State | Active, Paused or Revoked, with what brings it back. |

**Settings › 1Password** sums it up across your nodes in one line, for example "Backs up keys for 5 vaults on 2
nodes. Paused on Offsite."

### What each grant state means

| State | Meaning | What brings it back |
| --- | --- | --- |
| Active | This Mac backs up these vaults' keys without asking. | Nothing to do. A backup that includes other vaults adds them with one approval on this Mac. |
| Paused | More than 60 vault keys were exported in an hour, so the node paused the grant. | The next backup asks once on this Mac and resumes it. If it also adds vaults, it asks a second time. |
| Revoked | The grant ended. The panel says why: key backup was turned off, this Mac was unpaired, the account was deactivated or lost the export permission, someone signed in with a recovery code, the account's multi-factor sign-in was reset, or this Mac hadn't connected for 90 days. | Fix the cause first (for example, pair this Mac again). The next backup then makes a new grant, with one approval on this Mac. |
| Not active | The node doesn't back up keys under this grant right now. | The node's web console shows why. |

A grant that was carried over at an upgrade says so. It keeps working as it is, and a backup that includes other vaults
adds them with one approval on this Mac. A node without key-backup grants says "*node*'s Vaulthalla has no key-backup
grants"; update Vaulthalla on the node to see them here and to back up with one approval.

### Stop backup from this Mac

**Stop Backup…** on the panel stops this Mac backing up keys for that node. It asks first. Nothing already stored in
1Password is touched, and no approval is needed. A stopped grant can't be resumed: the next backup from this Mac asks
once on this Mac and makes a new grant.

## Restore keys to a node

Select a vault on **Recovery Keys** and choose **Restore from 1Password…**. The sheet shows what 1Password stores
next to what the node reports:

| Choice | What it does |
| --- | --- |
| Verify | The comparison itself: each key version **Matches** or **Differs** from the node's key check. Nothing is sent. |
| **Export to File…** | Writes the keys in the `vh vault keys export` format to a file you choose, readable only by you. The file holds the vault's keys unencrypted: keep it somewhere only you can read, or encrypt it. On the server it imports with `vh vault keys import <vault> --file <file>`. |
| **Restore…** | Sends the versions back to the node over the paired connection. You confirm by typing the vault's name. Only the node's answer calls the vault recovered. |

:::callout[The node takes back only keys the vault had]{variant="info"}
A restore is recovery, not key import. The node accepts a key version only when its own attestation proves the
version belonged to that vault. It never accepts a key you made yourself, and a version it can't prove is reported
and not written.
:::

A version the node can't prove is usable only through **Salvage…**, a separate step with its own confirmation: the
node re-encrypts the files that key opens under a new key it creates, and reports any file it couldn't open. An
interrupted salvage resumes when you run it again.

## If it doesn't work

::docs-table[Key backup problems]{kind="problems"}
| Symptom | Cause | Fix |
| --- | --- | --- |
| **Check** never connects, or "1Password didn't answer in time" | 1Password is waiting for your approval, isn't running, or doesn't allow other apps. | Look for 1Password's prompt. Check that 1Password is open and signed in, and that **Integrate with other apps** is on. |
| **Check** can't find the account | The account name doesn't match. | Enter it exactly as it appears at the top of 1Password's sidebar. |
| A mirror reads "Backed up on its own" | Desktop couldn't confirm it is a mirror of a vault on another paired server (the reason shows under the vault's name). | Pair this Mac with both servers, signed in as a super admin on each, and update Vaulthalla on them. A detached or diverged copy stays separate on purpose. |
| A mirror's backup fails with "doesn't hold the same keys" | An older item for that mirror and the vault's item disagree about a key. | Nothing was changed. Compare both items in 1Password, then [report a problem](/troubleshooting#report-a-problem). |
| A vault reads **Mismatch** | 1Password and the node disagree about a key. | Open **Restore from 1Password…** to compare by key check. Desktop never resolves this on its own; if you can't tell why, [report a problem](/troubleshooting#report-a-problem). |
| A vault reads **Unknown** | The node didn't answer. | Check that the node is connected, then **Check 1Password** again. |
| The grant reads **Paused** | More than 60 vault keys were exported in an hour. | Back up again: it asks once on this Mac and resumes the grant. |
| "*node* needs this Mac's approval key first" | This Mac has no approval key on the node, and the node's Vaulthalla doesn't let it set one up without the web console. | Update Vaulthalla on the node, or choose **Set Up Approvals on This Mac…** on the node's **Devices › This Mac** and approve it once in its web console. Then back up again. |
| "*node* asked for an approval for this vault's key" | The node asked for an approval on that vault's export after the run had covered it, for example because the grant was paused in the middle. | Back up again. |
| No notification about keys that need backup | macOS doesn't allow Vaulthalla's notifications. | Turn them on in **System Settings › Notifications**. |

## What this does not do

- It doesn't back up your files, the server's database or its configuration. Those need their own backups: see the
  server's [Backup And Recovery](https://vaulthalla.io/docs/server/vaults/backup-and-recovery).
- It doesn't back up to anything other than your own 1Password.
- AI apps can never export or import vault keys through Desktop.
