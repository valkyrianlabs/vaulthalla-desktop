---
title: Mirrored vaults
navTitle: Mirrored vaults
description: Offer a vault to a linked server, accept offers, read what each mirror state means, act on a mirrored vault, review held changes, reconnect a once-mirrored pair, and keep opaque copies with Vaulthalla Desktop.
order: 40
status: published
tags:
  - mirrors
  - linked-servers
  - recovery
---

# Mirrored vaults

A mirrored vault lives on two [linked servers](/linked-servers). Its **core** owns it and takes every change; the
other server keeps a **mirror**, a copy that follows the core and can take over from it. Desktop offers the same
actions as the web console's Linked servers pages, with the same words and the same confirmations.

You need:

- Vaulthalla 1.27 or later on both servers (1.28 or later to [reconnect](#reconnect-a-once-mirrored-pair) a pair);
- a link between them (see [Link two servers](/linked-servers));
- a super admin account: only super admins can see and manage mirrored vaults.

Each node running 1.27 or later has a **Mirrored Vaults** section in the sidebar. There is no server docs page on mirrors
yet; the server's release notes for [1.27.1](https://github.com/valkyrianlabs/vaulthalla-server/releases/tag/v1.27.1)
and [1.28.0](https://github.com/valkyrianlabs/vaulthalla-server/releases/tag/v1.28.0) describe them.

:::toc[On this page]{depth="2" theme="compact"}
:::

## Mirror a vault

:::steps

### Open Mirrored Vaults on the vault's server

Select the node that owns the vault and open **Mirrored Vaults**. Choose **Mirror a vault**. It stays disabled until
the node has a linked server.

### Pick the vault and the linked server

**Vault** lists this server's vaults that aren't mirrored yet. **Linked server** is the server that keeps the copy.
Nothing is picked for you.

### Offer it

Choose **Offer it**. Desktop says "Offered *vault* to *server*. It starts once that server accepts."

:::

The other server checks the offer, and a super admin there accepts it, unless that server
[accepts every vault](#settings-per-linked-server) from this one. It then receives the vault's keys and copies the
files. Until the first copy finishes, the copy is read-only there. The vault's state moves through **Waiting for an
answer**, **Sending keys**, **Starting** and **First copy** to **Live**.

## Accept or decline an offer

Offers from other servers appear in the **Offers** panel at the top of **Mirrored Vaults** on the receiving node.
Each shows the server it comes from, the vault's size and file count, its owner there, the role it gives on this
server, whether it keeps file versions, and when it expires.

- **Accept** asks once more: this server creates the vault as a copy of the other server's vault and receives its
  keys. The other server stays the core. The keys come next, then the first copy.
- **Decline** asks once more: the other server is told, and nothing is copied. It can offer the vault again later.

Offers this server made are listed under **Offered by this server**, with **Cancel the start…** while they are
unfinished.

## Read the list

**Mirrored Vaults** lists every vault this server mirrors with a linked server. Use **Filter Vaults** in the toolbar
to narrow it.

| Column | Shows |
| --- | --- |
| Vault | The vault's name on this server. |
| Other server | The linked server on the other end. |
| This server is | This server's role: Core, Mirror, Orphaned copy, Starting or Detached (see below). |
| State | How the mirror stands now (see [What each state means](#what-each-state-means)). |
| Pending | On the core: changes the mirror hasn't acknowledged yet. On the mirror: changes made here that the core hasn't confirmed yet. |
| Last confirmed | When the two copies last agreed. |
| Link | Connected, Not connected, Unlinked or Unknown. |

Click a vault to open its detail page; ⌘[ goes back to the list. Under **Vaults**, a mirrored vault's
inspector says "Mirrored with *server*".

### Roles

| This server is | Meaning |
| --- | --- |
| Core | This server owns the vault; the other server keeps a copy. |
| Mirror | This server keeps a copy of the other server's vault. |
| Orphaned copy | The other server ended the mirror and this server kept its copy. It is read-only and follows nothing. |
| Starting | An offer is under way, in one direction or the other. |
| Detached | This vault was a mirror and stands on its own now. |

## What each state means

The detail page says the same thing in a full sentence, with the other server's name, and a **What to do** line.
A state the server didn't report reads **Unknown**: nothing is shown as healthy by guess.

| State | What it means | What to do |
| --- | --- | --- |
| Live | Changes reach the other server as they happen. On the mirror, changes made there go to the core first and come back once it accepts them. | Nothing. |
| Live, link down | On the core: the link is down. Changes keep working here and reach the mirror when it reconnects. | Check the link under Linked servers in All Nodes. |
| Read-only: link down | On the mirror: the link is down, so the copy is read-only until it reconnects. | Check the link. To use the copy on its own now, detach it. |
| First copy | The mirror is copying the core's files, with progress in entries. The copy is read-only until it finishes. | Wait. |
| Paused | The mirror is paused; the copy is read-only. The sentence gives the reason when the server reports one. | Follow the reason given. |
| Diverged | The copy stopped matching the core's, so it stopped following it. The core keeps working; the copy is read-only. | Resync the copy, or detach it. |
| Expired | The copy fell too far behind: the core no longer keeps the changes it missed. The copy is read-only. | Resync the copy, or detach it. |
| Stopped | The copy stopped following the core, with the reason when known. The copy is read-only. | Resync it (needs the link), or detach it. On the core: resync it on the other server, or end the mirror. |
| Switching | The core role is moving between the two servers. The vault is read-only on both for a moment. | Wait; it finishes or changes nothing. |
| Replaced as the core | The other server took over as the core while this one was cut off, and this server holds changes it never received. Read-only here. | Resync to follow the new core (your changes are kept as held changes), detach, or reconnect. |
| Both took over | Both servers took over as the core while they were cut off. Read-only on both. | On the server whose files should not stay, resync or detach the vault. |
| Took over | This server took over as the core and takes changes. The old core hasn't returned and may hold changes this server never received. | Nothing now. When the old core returns, it stops taking changes and follows this server. |
| Being deleted | On the core: the vault is deleted and is purged on the date shown. Then the copy is removed or left as an orphaned copy. | To keep it, restore it from **Vaults › Deleted vaults** before the purge. |
| Core is deleting it | On the mirror: the copy is read-only until the purge date, then removed or kept as an orphaned copy. | To keep the files here whatever happens, detach the copy before then. |
| Orphaned copy | The other server ended the mirror and this server kept the copy. | Keep it with **Detach…**, or remove it with its keys. |
| Detached | A standalone vault that still shares its keys with the original. | Re-keying it is recommended. |
| Unknown | The server didn't say how the mirror stands. | Refresh (:kbd[⌘+R]), and check that the node is connected. |

While a mirror is starting, its state is one of these:

| State | Meaning |
| --- | --- |
| Waiting for an answer | Offered to the other server. It starts once that server accepts. |
| Waiting for you | The other server offered this vault. Accept or decline it under **Offers**. |
| Sending keys | The offer was accepted and the vault's keys are being sent and checked. |
| Starting | The vault was created on the mirror and its first copy is starting. |
| Declined | The offer was declined. Nothing was copied. |
| Cancelled | The start was cancelled. Nothing more happens. |
| Offer expired | The other server didn't answer in time. Offer the vault again. |
| Failed | The start failed. Cancel it, then offer the vault again. |

### The detail page

Besides the state and **What to do**, a vault's detail page shows:

- **Details**: the other server, the link, the position (the last change number), when the copies were last
  confirmed and compared (**Matched**, **Differed** or **Not compared yet**), changes waiting for the core, held
  changes, files whose contents aren't here, the access the core gives here ("Nothing yet: nobody here can open it"
  or a role), when it was mirrored, and the first copy's progress.
- **Settings**: how this server answers the linked server's offers and removals, and the versions kept here.
- **Actions**: only the ones that apply now (next section).

## Act on a mirrored vault

The detail page offers only the actions that fit this server's role and the vault's state; the server checks again
and refuses with its own sentence. Every action asks first, and none of them is the default button, so Return never
confirms one.

| Action | Offered | What it does | You confirm by |
| --- | --- | --- | --- |
| **Switch the core…** | Core or mirror, while Live | Makes the other server the core; this server keeps a copy. The vault is read-only on both for a moment; if anything goes wrong, nothing changes. | Clicking **Switch**. If the old core would keep no access, ticking "Switch anyway, without access for the old core" first. |
| **Take over as core…** | Mirror, once the first copy is finished, unless it diverged | Makes this server the core without asking the other, for when it is gone for good or can't be reached. If the other server still answers, the server refuses: switch instead. | Reading the warning and the counts of pending changes and missing files, then typing the vault's name. |
| **Resync…** | Mirror that diverged, expired or stopped; a replaced core | Starts the copy over from the core's files. Files already here aren't fetched again; anything made here that the core doesn't have is kept as held changes. Needs the link. | Clicking **Resync**. |
| **Detach…** | Mirror, orphaned copy, replaced core, a core that took over | Makes this copy a standalone vault on this server without asking the other server. Nothing is deleted on either. It keeps the original's keys until it is re-keyed. | Reading the preview (files whose contents aren't here, with a copyable list), choosing the owner, typing the vault's name. |
| **Detach a copy…** | Mirror, orphaned copy | Writes a new, separate vault from this copy, with its own key. The copy stays as it is. Folders, files and links come along; the trash, versions, shares and access rules don't. | Naming the new vault (blank: "*vault* copy"), choosing its owner, **Write the copy**. It runs on the server: you can close the sheet and come back. |
| **Versions…** | Mirror | Keeps previous versions of what the core replaces or deletes, on this server only. Find them in a file's Recovery History. Blank limits mean 10 versions and 30 days; 0 means no limit. | **Save**. |
| **End the mirror…** | Core | Ends the mirror at once; the other server is told when reachable. Choose whether it keeps its copy (**Keep it there**, the default: an orphaned copy) or removes it. | Clicking **End the mirror**. |
| **Remove the copy…** | Orphaned copy | Removes the copy and its keys from this server for good. The other server isn't affected. | Typing the vault's name. |
| **Cancel the start…** | A start that hasn't finished | Stops before anything more is copied. Anything already created for it on this server is removed. | Clicking **Cancel the start**. |
| **Reconnect…** | Detached, orphaned copy, replaced core, both took over | Mirrors the vault with the same server again. See [below](#reconnect-a-once-mirrored-pair). | Typing the vault's name; the other server's admin approves. |

When the server refuses, the sheet shows its sentence. If the node asks for an approval this Mac can't give, Desktop
shows the node's message and "This Mac can't give that approval."; do that action in the node's web console.

## Held changes

A held change is a change made on the mirror that the core refused. The file went back to the core's version, and
the change is kept on the mirror with the reason until you decide. They are listed under **Held changes** on the
vault's detail page.

| Choice | What happens |
| --- | --- |
| **Retry** | Sends the change to the core again, as the person who made it. If the core refuses again, it is held again. Needs the vault to be live here. |
| **Discard** | Asks first, then drops the change. Nothing in the vault changes. For a conflict copy, only the record goes; the conflict copy stays in the vault. |
| **Save their version** | Saves the held version to a file you choose. A version too large to download here shows the `vh mirror save` command to run on the server. |

**Show retried and discarded** brings back what was already handled.

## Settings per linked server

Under the list, the **Per linked server** line has **Settings**, which opens **Mirror settings for *server***. Each setting decides how this server
treats one linked server:

| Setting | On | Off |
| --- | --- | --- |
| Accept every vault *server* offers | Offers from that server are accepted without asking a super admin here. | Each offer waits here for a super admin. |
| Keep the vaults *server* removes | When that server ends a mirror and asks to remove the copy, the copy stays here as an orphaned copy. | The copy is removed. |
| Mirror every vault to *server* | This server offers that server every vault it owns, new ones included. | Each vault is offered by hand. |

Turning on **Accept every vault** or **Mirror every vault** first says what it lets through and needs one more
click. A setting reads **Not reported** when no mirrored vault reports it yet; choosing a value sets it.

## Reconnect a once-mirrored pair

When a vault that was mirrored with a server should be mirrored with it again, and the two copies drifted apart,
**Reconnect…** mirrors it again. It takes both servers' admins, and nothing changes on either server until both have
said yes. Nothing is dropped: the losing versions are kept as held changes or conflict copies.

:::steps

### Ask the other server

On the vault's detail page, choose **Reconnect…** and pick the linked server. Desktop sends a request and shows
"Waiting for *server*'s admin" while they decide whether to let it compare.

### The other admin accepts the comparison

On the other server, the request appears under **Relink requests** on **Mirrored Vaults**. Their admin chooses
**Accept…** and confirms once more, or **Decline**.

### Choose whose tree wins

Desktop compares the two trees. If they are the same, it says so. Otherwise choose:

- **Keep this server's** or **Keep *server*'s**: that tree wins everywhere;
- **Review each change…**: pick the core, a default, and a choice per entry or per kind of change (50 entries a
  page), then **Apply this plan…**.

### Confirm and propose it

The confirmation names the outcome ("*server*'s data wins everywhere", or "*server* becomes the core; the plan
decides each entry"). Type the vault's name to propose it. Desktop then shows "Waiting for *server*'s admin":
nothing has changed yet.

### The other admin approves

Under **Relink requests**, their admin chooses **Review and approve…**, reads the outcome and what each server gains,
types the vault's name and approves. A changed plan, or a change to the vault since, voids the approval.

:::

**What you'll see:** "Relinking *vault* with *server*". The vault is read-only here until the copy completes.
Declining at either step ends the relink on both servers, and neither copy changes.

## Opaque copies

An **opaque copy** keeps one of your vaults on a linked server as ciphertext only: that server stores it and reports
on it, but holds no usable keys and can't read file names, folders or contents. The server that owns the vault's keys
publishes its encrypted files and manifest to the copy, at once and again after every change. The server's guide,
[Opaque Copies](https://vaulthalla.io/docs/server/mirroring/opaque-copies), explains what the other server can and
can't see, how to recover a vault from a copy, and the limits. Desktop shows and manages copies on **Mirrored Vaults**,
with the web console's words; recovering from a copy stays on the server's command line.

You need a Vaulthalla release with opaque copies (the release after 1.37) on both servers. On an older node,
**Offer an opaque copy** stays disabled and says the node's Vaulthalla needs an update, and no copies are listed.

:::steps

### Offer a vault, on the server that owns its keys

Choose **Offer an opaque copy** at the top of **Mirrored Vaults**. Pick one of this server's own vaults (a copy of
another server's vault held here isn't listed) and a linked server. A server that can't take it now is marked
unavailable, with the reason: its link is down, it runs a version without opaque copies, it already holds the vault,
or it was unlinked. **Manifest generations to keep** is optional: blank keeps this server's default. Before you confirm,
the sheet lists what the other server will hold and what it never gets. Choose **Offer copy**.

### Accept it, on the server that will hold it

The offer appears under **Opaque copies offered to this server**, with what this server would hold. **Accept** creates
an empty opaque vault there, which the server that owns the keys then publishes to; **Decline** tells the other server and creates
nothing. Nothing accepts an offer on its own, and an unanswered offer expires after 7 days.

:::

The **Opaque copies** panel under the list shows every open offer and copy, in both directions:

| Row | Shows | Actions |
| --- | --- | --- |
| *vault* offered to *server* | Waiting for the other server, and when the offer expires. | **Cancel offer** |
| *vault* held by *server* | How publishing goes: **Never published**, **Publishing**, **Up to date**, **Behind** (with the reason, the next attempt and the last error) or **Publishing failed** (with the reason; it waits for you), the generation the copy holds, and from which generation on it is restorable in full. | **Sync now**, **End copy** |
| *vault* held here for *server* | **Linked**, or **Ended** when its link ended and the copy is kept here, closed, until you remove it. | **Remove copy** |

**End copy** asks what the other server does with its copy, with no answer chosen for you: **Remove it there** (it
deletes the copy once it is told; this can't be undone) or **Keep it there, closed** (it keeps the ciphertext until its
operator removes it, and the vault can't be offered to it again until then). The copy shows **Ending** until the other
server has been told. **Remove copy** deletes a copy this server holds; the server that owns the keys is told.

When the server refuses, Desktop shows the web console's sentence for the reason. Offering, removing a copy and ending
one with **Remove it there** need a person's approval on the server: if the node asks for one, Desktop shows its
message and "This Mac can't give that approval."; do that action in the node's web console. AI apps can't see or act
on opaque copies.

## Delete a mirrored vault

Deleting a vault from **Vaults** works differently when it is mirrored:

- **On the core**, you must choose what happens to the copy on the other server: **Leave it there** (it stays as an
  orphaned copy once this vault is purged) or **Remove it too** (unless that server keeps removed vaults). Nothing is
  preselected. Until the purge, the copy is read-only there, and restoring the vault keeps the mirror.
- **A copy held here** can't be deleted. Detach it first to make it this server's own, or end the mirror on the
  core. **Open its mirror** takes you there.
- **An orphaned copy** is removed from its mirror page with **Remove the copy…**.

## If something doesn't work

::docs-table[Mirror problems]{kind="problems"}
| Symptom | Cause | Fix |
| --- | --- | --- |
| No **Mirrored Vaults** in the sidebar | The node runs Vaulthalla older than 1.27. | Update Vaulthalla on the node. |
| "Only super admins can see and manage mirrored vaults." | This Mac's account on the node isn't a super admin. | Pair this Mac as a super admin, or ask one. |
| **Mirror a vault** is disabled, or the page says "Link a server first" | The node has no linked server. | [Link two servers](/linked-servers) first. |
| An action you expect isn't there | Actions follow this server's role and the vault's state. | Check the state above. "*node* doesn't offer this" means Vaulthalla on that node needs an update. |
| **Resync…** is disabled | The link to the core is down. | Check the link under Linked servers in All Nodes. |
| "This Mac can't give that approval." | The node wants an approval that only its web console can give. | Do the action in the node's web console. |
| An offer stays **Waiting for an answer** | Nobody on the other server accepted it yet. | Ask a super admin there to accept it under **Offers**, or turn on **Accept every vault** there. |
| **Offer an opaque copy** is disabled | The node's Vaulthalla has no opaque copies yet, the node has no linked server, or the list hasn't loaded. | Update Vaulthalla on the node, or link a server first. |
| A server is listed as unavailable in **Offer an opaque copy** | Its link is down, its version can't hold opaque copies, it already holds the vault, or it was unlinked. | Follow the reason shown beside it. |

## What mirroring is not

- It is not clustering: a mirrored vault is one core plus one copy, on two servers.
- It is not a backup of the server: both copies follow the same changes. Keep backups as described in the server's
  [Backup And Recovery](https://vaulthalla.io/docs/server/vaults/backup-and-recovery).
- AI apps can't act on mirrored vaults or opaque copies: the AI bridge lists no mirror tools and refuses `vh mirror`
  commands.
