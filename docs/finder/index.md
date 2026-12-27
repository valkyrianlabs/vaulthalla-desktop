---
title: Vaults in Finder
navTitle: Finder
description: Show Vaulthalla vaults in Finder under Locations, open files on demand, keep files downloaded, and learn how conflicts, revoked access and offline use work.
order: 20
status: published
tags:
  - finder
  - file-provider
  - files
---

# Vaults in Finder

Desktop can show any vault you may browse in Finder, through Apple's File Provider, like iCloud Drive. Files stay
on the server and download when you open them. Every listing, download and change is checked by the server under
your own Vaulthalla account, whatever the vault's backing: a local disk, or an S3 bucket with smart cache.

A server on 1.41.0 or later may have a file only in the vault's buckets. Opening it in Finder then takes longer, because the
server downloads the whole file from a bucket first, and the provider may charge for that. Finder can't show which files
those are, and it doesn't ask: **Keep Downloaded** on a folder gets every one of them. Desktop's
[Files](/nodes#files-on-the-servers-disk) marks them.

:::toc[On this page]{depth="2" theme="compact"}
:::

## Turn a vault on

:::steps

### Choose the vaults

Choose **Add to Finder** in the vault's inspector in **Vaults** (or from its row's context menu), or beside the path
bar in **Files**. After pairing, **Show a Vault in Finder…** opens your available vaults in **Files**. **Settings ›
Finder** lists your vaults across every paired node, each with a switch. Your account needs access to browse an
active vault before you can add it.

### Allow Vaulthalla in System Settings

The first time, choose **Allow in System Settings…** and turn Vaulthalla on under **System Settings › General ›
Login Items & Extensions › File Providers**. Return to Desktop to see the updated status. Additional vaults you
select while macOS waits for approval appear once you allow Vaulthalla.

### Open it in Finder

The **Finder** column in **Vaults** shows each vault's state as a mark (table below); hover over it for the state in
words. Once a vault is **In Finder**, choose **Open in Finder** in its inspector, or look under **Locations** in
Finder's sidebar.

:::

### What a vault's state means

Desktop reads each state from macOS whenever it becomes active and whenever macOS reports a change, so a vault you
remove or turn off outside Desktop shows here too.

| Mark | State | Meaning | What to do |
| --- | --- | --- | --- |
| Green check | In Finder | The vault is in Finder. | Nothing. |
| Grey cross | Not in Finder | The vault isn't in Finder. | **Add to Finder** if you want it there. |
| Clock | Adding to Finder… | macOS is adding the vault. | Wait a moment. |
| Orange mark | Waiting for approval in System Settings | macOS hasn't allowed Vaulthalla's Finder extension yet. | Choose **Allow in System Settings…** and turn Vaulthalla on under **File Providers**. |
| Orange mark | Added once Vaulthalla is on in System Settings | Queued: only the first vault is added before you allow Vaulthalla. | The same: allow Vaulthalla, and the rest follow. |
| Orange mark | Turned off in System Settings | Vaulthalla was turned off under **File Providers** after the vault was in Finder. | Choose **Allow in System Settings…** and turn it back on. |
| Orange mark | Stuck waiting for approval | macOS left this vault waiting, with nothing in System Settings to approve. | Choose **Add Again**. |
| Orange mark | Turned off outside Vaulthalla | macOS reports this vault turned off while others are on. | Choose **Add Again**. |
| Orange mark | Removed outside Vaulthalla | The vault left Finder without Desktop removing it, for example removed in Finder or with a command-line tool. | Choose **Add to Finder Again**, or **Dismiss** to show it as not in Finder. |
| Orange mark | Disconnected, Hidden | macOS reports the location as disconnected, or hidden. | Check that the node is connected; see [Troubleshooting](/troubleshooting#finder-shows-no-vault). |

In **Settings › Finder**, a vault your account can't browse, or an inactive vault, says so, and its switch can't be
turned on. Ask an admin of the node for access, or activate the vault.

## Where vaults appear

Each vault appears under **Locations** in Finder's sidebar, named `<vault> · <node>`, for as long as it's in Finder.
The **Sidebar** part of the vault's **Finder** section in its inspector offers what Desktop can do for the sidebar:

- **Drag to Favorites**: drag it into **Favorites** in a Finder window's sidebar, and Finder adds the vault there. You
  can also drag the vault's folder from Finder into **Favorites**.
- **Make Alias…** saves a Finder alias to the vault's folder wherever you choose.

macOS gives apps no way to add Favorites or sidebar items themselves, so Desktop can't do it for you: Finder adds a
Favorite only when you drop it there. If you take the vault out of Finder's sidebar, it is still in Finder (Desktop
keeps showing **In Finder**): show it again with **Finder › Settings › Sidebar**, or drag it into **Favorites**. To
take the vault out of Finder for good, use **Remove from Finder** (below).

From **Settings › Finder** you can also open the vault in Desktop's file browser or use **Make Alias…**. Dragging a
row from Settings into a Finder window also creates an alias.

## Files on demand

- A file downloads when you open it. Large files are read in ranges, so an app that reads only part of a file
  doesn't wait for all of it. A small read downloads about what it reads, in pieces of at least 256 KiB. A file read
  from start to end (copying it with `cat`, playing a video) downloads in growing pieces of up to 64 MiB, the next
  one already on its way, so it arrives about as fast as a download in the app.
- macOS removes downloaded copies when it needs the space. They download again when you next open them.
- Finder shows its own cloud status icons.
- Files that are only on the server still get thumbnails in Finder's icon and list views and in the column view's
  preview, from the server's own previews (photos, PDFs, camera RAW photos, and video posters where the server makes
  them). Nothing is downloaded for a thumbnail. Files the server has no preview for keep their icon. Opening a file,
  or a full Quick Look preview with the space bar, downloads it like any other open.
- Desktop-held vaults (Managed Storage) have no server that can read them, so Desktop makes their thumbnails itself
  (photos, camera RAW photos, PDFs and video posters) whenever it has a file in hand: when you add or save a file, and
  when a file downloads. It keeps them on this Mac only, encrypted with the vault's own key, so a file macOS removes
  to save space keeps its thumbnail. A file this Mac hasn't had in hand since it last changed shows its icon until it
  downloads here once.

To keep files on this Mac, use Finder's context menu:

| Menu item | What it does |
| --- | --- |
| **Keep Downloaded** | Downloads the file or folder and keeps it on this Mac. Everything in a kept folder is kept too. |
| **Allow Removing Download** | Lets macOS remove the downloaded copy again when it needs space. |
| **Download Now**, **Remove Download** | The system's own commands, for one-off downloads and removals. |

## Open in Vaulthalla

Choose **Open in Vaulthalla** in Finder's context menu on a file or folder in a vault to see it in Desktop: Vaulthalla
comes to the front on that node's **Files**, with a folder opened, or a file's folder opened and the file selected.
With several items selected, their folder opens with them selected. If Vaulthalla wasn't running, it opens first.

If the item has moved on since Finder last showed it, Desktop lands on the nearest thing that still exists and says
so in one line above the browser: the closest folder above one that's gone, the folder without a file that's gone,
or the vault list when the vault is gone. When the Mac no longer has the node at all, Desktop shows All Nodes and
says why. A vault with an identity check still asks for it first. Desktop-held vaults (Managed Storage) don't have
this item, since Desktop's Files doesn't show them.

## Files you add

A file you drag, copy or save into a vault in Finder uploads right away, as soon as macOS hands it over, up to four
files at a time. Like iCloud Drive, the copy on this Mac stays downloaded after the upload and becomes removable:
macOS may remove it when it needs the space, and **Remove Download** removes it now. A copy is never removable before
the server has the file. Files you add to a folder you keep downloaded are kept too.

The server makes its previews from the uploaded file, as for a file uploaded in the web console, so the file's
thumbnail appears in Desktop's **Files** and in the web console soon after the upload finishes. A video's poster
is made the first time the video is shown.

## Changes and conflicts

You can create, edit, rename, move and delete files and folders in Finder, as your permissions on the server allow.

- Deleting moves the item to the server's trash, not to the Mac's Trash. You can
  [bring it back](/nodes#bring-back-a-deleted-file) in Desktop's **Files** until its time there is over.
- Files larger than 8 MiB upload in resumable parts on servers that support them (1.20 or later).
- Desktop never overwrites a newer version on the server. When the server's file changed since you started
  editing, your edit is uploaded beside it as `<name> (conflict from <Mac name> <date>)`, for example
  `Budget (conflict from Studio 2026-11-28 1430).xlsx`, and the server's version stays in place. Both are then in the
  folder for you to compare.
- Symbolic links are read-only. `.DS_Store` files are never uploaded.

## With the app closed

Finder keeps working when Vaulthalla is quit. The extension has its own read-only access, and a background item
(`Vaulthalla --agent`, registered while any vault is in Finder) asks each node every 60 seconds whether anything
changed. Settings › Finder shows what that background item is doing:

| Settings › Finder says | What it means |
| --- | --- |
| **Finder stays up to date while Vaulthalla is closed** | It's running; the line under it says when it last checked. |
| **Background item on, not running yet** | macOS has it but it hasn't checked in for three minutes. It starts within a minute of being turned on. |
| **Keep Finder up to date while Vaulthalla is closed** | It's off under **Login Items & Extensions**. Turn it on there. |
| **Background item not registered** | Vaulthalla hasn't registered it yet; it tries again while the tab is open. |
| **Couldn't turn on the background item** | macOS refused, in its own words. |

Each of them links to **Login Items**. Nothing shows while no vault is in Finder: the background item is only
registered while one is.

## When access ends

When the server says this Mac may no longer open a vault, because this Mac was revoked, the node was removed from
Desktop, or your account lost access to the vault, Desktop removes the vault from Finder. Edits that were not yet
uploaded are moved aside rather than deleted. Settings › Finder lists the vault under **Removed from Finder** with
the reason.

:::callout[Downloaded copies stay downloaded]{variant="warning"}
Anything your account may view can be downloaded to this Mac. Revoking access stops new downloads and removes the
vault from Finder, but files already downloaded for offline use can't be revoked after the fact.
:::

## Take a vault out of Finder

Choose **Remove from Finder…** in the vault's inspector, in its row's context menu in **Vaults**, from the context menu
of the Finder control in **Files**, or turn off its switch in **Settings › Finder**. Desktop asks first:

- Its files stay on the server, and the copies downloaded to this Mac are removed.
- Desktop first asks macOS for changes that haven't finished uploading. If there are any, or macOS doesn't answer,
  it says so, and you can cancel and let them finish.
- If you remove it anyway, changes that hadn't uploaded aren't deleted: macOS moves them to a folder on this Mac, and
  Desktop tells you where, with **Show in Finder**. They are not on the server until you copy them back.

Afterwards the vault reads **Not in Finder**, and **Add to Finder** brings it back. Signing out removes every vault
from Finder.

## Limits

- Finder learns about changes made elsewhere by asking every 60 seconds, not by push.
- There are no custom Finder badges; Finder shows the system's own status icons.
- There is no "Open in web console" item yet. It is planned.
- Finder access needs a signed build of Desktop, such as the released app.

If a vault stays **Stuck waiting for approval**, see [Troubleshooting](/troubleshooting#finder-shows-no-vault).
For the server side of file access, see the server's
[Filesystem Access](https://vaulthalla.io/docs/server/vaults/filesystem-access).
