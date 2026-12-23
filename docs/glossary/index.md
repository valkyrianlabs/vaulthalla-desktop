---
title: Words used in Vaulthalla Desktop
navTitle: Glossary
description: Short definitions of the words Vaulthalla Desktop uses, from node and pairing to approval key, key-backup grant, lockbox, link, core, mirror and held change.
order: 85
status: published
tags:
  - glossary
  - reference
---

# Words used in Vaulthalla Desktop

The app, the web console and these docs use the same words. Each links to the page that explains it.

::docs-table[Glossary]{kind="terms"}
| Term | Definition |
| --- | --- |
| Node | A Vaulthalla server this Mac knows about. Each is a row in the sidebar. See [Working with nodes](/nodes). |
| Pairing | How this Mac signs in to a node: it gets its own key there, approved by a person who matches a six-digit code. See [Pair with a node](/getting-started/pairing). |
| Device | A paired Mac or app on a node. It acts as the account that paired it, with that account's permissions. See [Devices and approvals](/devices). |
| Pairing window | A short time during which a node accepts pairing requests for one account. Only one is open per node at a time. |
| Remote connections | The node setting that lets devices on other machines pair and connect. See [Remote connections](/devices#remote-connections). |
| Scope | A ceiling on what a device may do: read only, read and change, or everything. Never more than its account. |
| Approval key | A second Secure Enclave key, separate from the device key, that answers a node's request for a person's approval with Touch ID, Apple Watch or your Mac's password. See [Approvals](/devices#approvals-which-prompt-appears-when). |
| Kept on the server | A file or folder of an S3 vault that always stays on the server's disk. Other files may be in the vault's buckets only. Not the same as Finder's **Keep Downloaded**, which is about this Mac. See [Files on the server's disk](/nodes#files-on-the-servers-disk). |
| Finding | A warning or error a node reports about itself. It can be acknowledged or silenced. See [Health findings](/health). |
| Acknowledged | A finding someone marked as seen. It stops badging and notifying until it clears or gets worse. |
| Silenced | A kind of finding someone asked not to hear about, for a time or until turned back on. |
| Favorite | A node listed first in the menu bar panel. |
| Muted node | A node that sends no notifications and stays out of the menu bar icon's state. |
| Recovery key backup | A copy of a vault's encryption keys in your own 1Password. See [Recovery keys](/recovery-keys). |
| Lockbox | A one-time link that asks someone for a secret. Their browser seals the answer to a key only the Mac that created the lockbox holds, and the node keeps it in memory until it is opened there. See [Lockboxes](/lockboxes). |
| Key-backup grant | A node's permission for this Mac to back up named vaults' keys without asking. See [Key backup from this Mac](/recovery-keys#key-backup-from-this-mac). |
| Link | A lasting connection between exactly two servers, approved by a super admin on each. See [Link two servers](/linked-servers). |
| Mirrored vault | A vault kept on two linked servers. See [Mirrored vaults](/mirrors). |
| Core | The server that owns a mirrored vault and takes every change. |
| Mirror | The server that keeps a copy of a mirrored vault, following the core. |
| Offer | A server's proposal to mirror one of its vaults to a linked server, waiting to be accepted. |
| Orphaned copy | A copy that stayed on a server after the core ended the mirror. Read-only; it follows nothing. |
| Held change | A change made on the mirror that the core refused, kept with its reason until you retry or discard it. |
| Relink | Reconnecting a vault with the server it was once mirrored with, approved on both sides. Shown as **Reconnect…**. |
| MCP bridge | `vaulthalla-mcp`, the helper that gives AI apps the tools of your paired nodes. See [AI apps](/ai-apps). |
