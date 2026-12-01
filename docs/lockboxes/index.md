---
title: Ask someone for a secret with a lockbox
navTitle: Lockboxes
description: Send a one-time link that asks someone for a password, key or login, open what they seal with Touch ID on this Mac, save it to 1Password as a regular item and delete it from the server.
order: 55
status: published
tags:
  - lockbox
  - security
  - 1password
---

# Ask someone for a secret with a lockbox

A **lockbox** is a one-time request for a secret. You choose what to ask for (a website login, an API key, database or
SSH access, a Wi-Fi password), Desktop gives you a link, and you send it to the person who has the answer: a client, a
contractor, a colleague without an account. Their browser seals what they type to a key that only this Mac holds, the
link stops working, and the node keeps the sealed answer in memory until you open it here.

The node never sees the values and holds no key that could open them. Nothing about the answer reaches its database,
backups or logs. Lockboxes need a node on Vaulthalla 1.30 or later, and an account allowed to use them (the server's
`admin.lockbox.use` permission; see the server's [Lockbox](https://vaulthalla.io/docs/server/lockbox) page).

:::toc[On this page]{depth="2" theme="compact"}
:::

## Create a lockbox

:::steps

### Start one

Open a node's **Lockboxes** section and choose **New Lockbox…** (⌥⌘N).

### Say what you need

Give it a title (what you're asking for), check **From** (your name, as they'll see it) and add a message if it
helps. Add the fields to fill in, or start from a preset: **Website login**, **API key**, **Database access**,
**SFTP / SSH access** or **Wi-Fi network**. Each field has a label, a kind (Password, Username, Text, Web address,
Long text, Secret or key), an optional hint, and can be required. The form checks the node's limits as you type.

### Choose the options

Turn on **Let them add fields** for things you didn't think to ask for, and **Let them add a note** for a free-text
note. **Link works for** sets how long the link stays usable: 1 day, 3 days, 1 week, 2 weeks or 30 days.

### Copy the link now

Choose **Create Lockbox**. Desktop makes the lockbox's key on this Mac and shows the link **once**, with **Copy Link**
and **Copy Message** (a short message with the link, ready to paste into an email or chat). If you lose it, revoke the
lockbox and send a new one.

:::

Desktop learns the node's web address only from its email settings, which only super admins can read. Without it, the
link is shown as a path (`/lockbox#…`): put the address of the node's web console in front of it.

## What the person you ask sees

The link opens a page on the node's web console with your title, your name, your message and the fields. It needs no
account. When they send it, their browser seals the answer and sends only the sealed result, and the link stops
working. The key it seals to travels in the link after a `#`, the part of an address browsers never send to a server,
so the node can't swap in a key of its own.

## Open the answer

When the answer arrives, the lockbox shows **Ready to open** and, if you allow it, Desktop notifies you (see
[Notifications](#notifications)).

:::steps

### Open it with Touch ID

Choose **Open…**. macOS asks for Touch ID or your Mac's password; cancelling changes nothing, and you can open it again
later.

### Read and copy

Each answer appears under its label, hidden until you choose the eye button. The copy button marks the copy as
concealed for clipboard managers and clears the clipboard after 90 seconds. Rows they added and their note come after
the answers. If they left a required field empty, the sheet says which.

### Keep it, then clean up

Save the answers where they belong (with **Save to 1Password…**, below, or by hand), then choose **Delete from Server**.
**Close Without Deleting** leaves the sealed answer on the node until its retention ends, and you can open it again.
Either way the opened values exist only while the sheet is open: Desktop never stores them.

:::

If the answer was sealed for a different request than the one this Mac created, Desktop refuses to open it and says
the question was changed. Don't trust it: revoke the lockbox and ask again.

## Save to 1Password

**Save to 1Password…** on an opened lockbox stores its answers as a regular item in a 1Password vault you choose. It
uses the account set in **Settings › 1Password** (the same one [Recovery keys](/recovery-keys) uses). If no account is
set, the sheet says so and links to that setting.

The sheet shows the account, a **Vault** picker (the vault you last saved to with that account comes first), an
editable **Title** (the lockbox's title to start with), the item's category, and **What goes where**: each answer's
label and where it lands in the item. Values stay hidden. 1Password may ask you to approve with Touch ID.

::docs-table[How a lockbox becomes a 1Password item]{#lockbox-1password-mapping kind="terms"}
| The lockbox has | The item is | Where the answers go |
| --- | --- | --- |
| At least one Username and one Password answer | **Login** | The first username and password fill the login's username and password; every Web address answer becomes one of the login's websites. |
| A Secret or key answer and no Password answer | **API Credential** | The first secret is the credential, the first username (if any) the username. |
| Anything else | **Secure Note** | Every answer is a hidden field. |

In every case the other answers become labelled fields (hidden for Password and Secret answers, visible otherwise),
the rows the person added become hidden fields, and their note becomes the item's notes. Empty answers are left out.
The item is an ordinary 1Password entry: Desktop adds no tag, section or note of its own.

When the item is saved, the sheet offers **Delete from Server** as the next step, with **Keep on Server** beside it. If
saving fails, the sheet shows 1Password's message and nothing changes: the answers stay open so you can try again or
copy them. 1Password doesn't tell Desktop which vaults you may write to, so a read-only vault is listed too; saving
into it fails with that message.

## Delete from the server

**Delete from Server** asks the node to wipe the sealed answer, and the lockbox becomes **Collected**. Desktop drops
its key for the lockbox at the same time. Copy or save what you need first: afterwards the answer is gone from the node,
and this Mac doesn't keep it either.

Other ways to finish:

- **Revoke…** on a waiting or ready lockbox withdraws it. The link stops working and any answer is discarded unopened.
- **Remove…** on a finished lockbox takes it off the node's list.
- **Send Again…** on an expired or lost lockbox opens a new request with the same questions.

## States

::docs-table[Lockbox states]{#lockbox-states kind="terms"}
| State | Meaning |
| --- | --- |
| Waiting | The link works until it is used or expires. Nothing has been sent yet. |
| Ready to open | The answer is in, sealed so only this Mac can open it. |
| Answered | The answer is in, sealed for another opener: the device that asked, or the web console. Open it there. |
| Collected | The answer was opened and deleted from the server. |
| Revoked | The request was withdrawn. The link no longer works, and any answer was discarded. |
| Expired | The link stopped working before anyone answered, or nobody opened the answer in time and the node deleted it. |
| Lost | The node restarted while it held the answer, so the answer is gone. Send the request again. |

## Why answers get lost

A sealed answer lives only in the node's memory, never in its database or on disk. That keeps it out of backups and
off the disk, and it means a restart of the Vaulthalla service (an upgrade, a reboot, a crash) loses every answer that
was waiting to be opened: those lockboxes become **Lost**, and you use **Send Again…**. Waiting lockboxes are
unaffected; their links keep working.

## Only the Mac that created it can open it

The key that opens a lockbox is made in this Mac's Secure Enclave when you create it, and it never leaves. Opening
it asks for Touch ID or your Mac's password every time. No other Mac, no other macOS account on this Mac, and not the
web console can open it, and nobody can recover the key: a lockbox created here and not opened here can only be
revoked. A lockbox created on another device or in the web console shows **Answered** here, with who can open it.

Desktop keeps the key and the exact request it created in your account's keychain, for this Mac only, so an answer is
checked against what you asked rather than what the node serves. Keys of lockboxes the node has finished are removed
when the Lockboxes section loads.

## Notifications

**Settings › Notifications** has **A lockbox is ready to open**. It covers only lockboxes this Mac can open, and stays
quiet while that node's Lockboxes section is in front or the node is muted. One notification per lockbox; it is taken
back once the lockbox is opened, revoked or lost. See [Menu bar and notifications](/menu-bar).

## AI apps can't touch lockboxes

Lockboxes are excluded from Desktop's MCP bridge entirely, reading included: no AI app can list, create, open or
finish one, and the bridge refuses any lockbox command it is sent. The node excludes them from its own MCP surface
too. See [AI apps](/ai-apps).
