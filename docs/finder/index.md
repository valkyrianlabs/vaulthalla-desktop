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

:::toc[On this page]{depth="2" theme="compact"}
:::

## Turn a vault on

:::steps

### Choose the vaults

Choose **Show in Finder** on the vault's row or in its inspector in **Vaults**, or beside the path bar in **Files**.
After pairing, **Show a Vault in Finder…** opens your available vaults in **Files**. **Settings › Finder** still lists
your vaults across every paired node and lets you turn off their Finder locations. Your account needs access to
browse an active vault before you can show it.

### Allow Vaulthalla in System Settings

The first time, choose **Allow in System Settings…** and turn Vaulthalla on under **System Settings › General ›
Login Items & Extensions › File Providers**. Return to Desktop to see the updated status. Additional vaults you
select while macOS waits for approval appear once you allow Vaulthalla.

### Open it in Finder

Each row shows its state (table below). Once it says **In Finder**, click the control, or look
under **Locations** in Finder's sidebar.

:::

### What a vault's row says

| Row says | Meaning | What to do |
| --- | --- | --- |
| In Finder | The vault is in Finder. | Nothing. |
| Waiting for approval in System Settings | macOS hasn't allowed Vaulthalla's Finder extension yet. | Turn Vaulthalla on under **File Providers** in System Settings. |
| Added once Vaulthalla is on in System Settings | Queued: only the first vault is added before you allow Vaulthalla. | The same: allow Vaulthalla, and the rest follow. |
| Stuck waiting for approval | macOS left this vault waiting, with nothing in System Settings to approve. | Choose **Add Again** on the row. |
| Disconnected, Hidden | macOS reports the location as disconnected, or hidden from Finder's sidebar. | Check that the node is connected; see [Troubleshooting](/troubleshooting#finder-shows-no-vault). |
| Your account can't browse this vault, This vault is inactive | The switch can't be turned on. | Ask an admin of the node for access, or activate the vault. |

## Where vaults appear

Each vault appears under **Locations**, named `<vault> · <node>`. After it appears there, drag the link icon in the
vault's **Finder** column to **Favorites** in a Finder window. Finder creates the sidebar shortcut when you drop it.
You can also drag the vault's folder from Finder into **Favorites**.

From **Settings › Finder** you can open the vault in Desktop's file browser or use **Make Alias…** to save a Finder alias
to the vault's folder. Dragging a row from Settings into a Finder window also creates an alias.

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

To keep files on this Mac, use Finder's context menu:

| Menu item | What it does |
| --- | --- |
| **Keep Downloaded** | Downloads the file or folder and keeps it on this Mac. Everything in a kept folder is kept too. |
| **Allow Removing Download** | Lets macOS remove the downloaded copy again when it needs space. |
| **Download Now**, **Remove Download** | The system's own commands, for one-off downloads and removals. |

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

- Deleting moves the item to the server's trash and recovery, not to the Mac's Trash.
- Files larger than 8 MiB upload in resumable parts on servers that support them (1.20 or later).
- Desktop never overwrites a newer version on the server. When the server's file changed since you started
  editing, your edit is uploaded beside it as `<name> (conflict from <Mac name> <date>)`, for example
  `Budget (conflict from Studio 2026-11-28 1430).xlsx`, and the server's version stays in place. Both are then in the
  folder for you to compare.
- Symbolic links are read-only. `.DS_Store` files are never uploaded.

## With the app closed

Finder keeps working when Vaulthalla is quit. The extension has its own read-only access, and a background item
(`Vaulthalla --agent`, registered while any vault is in Finder) asks each node every 60 seconds whether anything
changed. If that background item is off, Settings › Finder says **Keep Finder up to date while Vaulthalla is
closed** and links to **Login Items**.

## When access ends

When the server says this Mac may no longer open a vault, because this Mac was revoked, the node was removed from
Desktop, or your account lost access to the vault, Desktop removes the vault from Finder. Edits that were not yet
uploaded are moved aside rather than deleted. Settings › Finder lists the vault under **Removed from Finder** with
the reason.

Turning a vault off yourself (**Remove from Finder**) asks first: its files stay on the server, and the copies
downloaded to this Mac are removed with it, so let changes finish uploading first. Signing out removes every vault
from Finder the same way.

:::callout[Downloaded copies stay downloaded]{variant="warning"}
Anything your account may view can be downloaded to this Mac. Revoking access stops new downloads and removes the
vault from Finder, but files already downloaded for offline use can't be revoked after the fact.
:::

## Limits

- Finder learns about changes made elsewhere by asking every 60 seconds, not by push.
- There are no custom Finder badges; Finder shows the system's own status icons.
- There is no "Open in web console" item yet. It is planned.
- Finder access needs a signed build of Desktop, such as the released app.

If a vault stays **Stuck waiting for approval**, see [Troubleshooting](/troubleshooting#finder-shows-no-vault).
For the server side of file access, see the server's
[Filesystem Access](https://vaulthalla.io/docs/server/vaults/filesystem-access).
