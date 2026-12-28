---
title: Working with nodes
navTitle: Nodes
description: Home, the All Nodes dashboard and each node's sections in Vaulthalla Desktop, from Overview and Files to Cost, S3 Gateway, Email and Devices, with keyboard shortcuts and links to the server documentation.
order: 30
status: published
tags:
  - nodes
  - administration
---

# Working with nodes

Vaulthalla opens on [Home](#home), the first row of the sidebar. Under **Servers** come **All Nodes**,
**Recovery Keys** and each paired server, a **node**. Click one, and its sections open beneath it, closing the node
open before; click it again to fold them away. A node opens on its Overview, or on the section you last had open on it
since Vaulthalla started; :kbd[⌘+1] to :kbd[⌘+9], the menu bar item, Home and the All Nodes cards open nodes the same
way. **Add Node…** sits at the end of the Servers list (also :kbd[⌘+N]). Desktop shows a section only when the node
supports it, and an action only when your account may use it: the server decides, as it does for the web console and
`vh`.

:::toc[On this page]{depth="2" theme="compact"}
:::

## Find your way around

| Section | What it's for | Notes |
| --- | --- | --- |
| [Overview](#overview) | Health, connection, devices and this Mac's key backup for the node. | Health needs the server's stats permission. |
| [Files](#files) | Browse, preview, upload and download vault files. | |
| [Vaults](#vaults) | The node's vaults; create new ones. | |
| [Mirrored Vaults](/mirrors) | Vaults copied to or from a linked server. | Super admins; Vaulthalla 1.27 or later. |
| [Credentials](#credentials) | How the node signs in to upstream S3 and R2 providers. | Can ask for Touch ID. |
| [Shares](#shares) | Share links. | |
| [Lockboxes](/lockboxes) | One-time links that ask someone for a secret only this Mac can open. | Vaulthalla 1.30 or later. |
| [Access](#access) | Users, groups and roles. | Can ask for Touch ID. |
| [Sync](#sync) | Uploads as they run, and how complete each vault's copy at every provider is. | Vaulthalla 1.44 or later. |
| [Sync Conflicts](#sync-conflicts) | Files whose vault and bucket copies diverged. | |
| [Cost](#cost) | Storage and transfer cost, alerts, budgets and the pricing source. | |
| [S3 Gateway](#s3-gateway) | The node's S3-compatible endpoint. | |
| [Email](#email) | How the node sends alerts, recaps and security notices, and who gets them. | Super admins. Can ask for Touch ID. |
| [Recovery Keys](/recovery-keys) | This node's vault keys and their 1Password backups. | Can ask for Touch ID. |
| [Devices](/devices) | This Mac's pairing, other devices, remote connections. | |

"Can ask for Touch ID" means: when **Ask before showing Recovery Keys, Credentials and Access** is on
in Settings › Security (see [Security](/security#sensitive-views)).

### Keyboard shortcuts

| Shortcut | Does |
| --- | --- |
| :kbd[⌘+0] | All Nodes |
| :kbd[⌘+1] to :kbd[⌘+9] | The first nine nodes in the sidebar |
| :kbd[⌘+R] | Refresh what you're looking at |
| :kbd[⌘+N] | Add Node… |
| :kbd[⌃+⌘+1] to :kbd[⌃+⌘+9] | In Files, the first nine vaults (**Node › Vault**) |
| :kbd[⌥+⌘+I] | In Files, show or hide the info sidebar (**View › Show Info**) |
| :kbd[⌥+⌘+1] to :kbd[⌥+⌘+5] | The node's Overview, then its Runtime, Filesystem, Storage and Activity pages |
| :kbd[⌥+⌘+S] | Show or hide the sidebar |

The **Node** menu also has **Go To** (every section of the selected node) and **Pair This Mac…** for a node that needs
pairing again.

## Set up a new server

The first time you open a new server (Vaulthalla 1.44 or later) as a super admin, its setup guide opens: a few questions
about deleted files and vaults, who can get in, cost and disk space, the first vault, and what happens if the server breaks. It is the
same guide as in the web console, with the same answers, so you can start in one and go on in the other.

- **Continue** saves that answer at once. **Later** closes the guide and keeps your place.
- **Use Recommended…** answers everything nobody has answered yet. It never lowers a protection that is on.
- Until it is finished, the guide is at the top of the node's Overview, then at the end of it.

This Mac saves the answers with its own pairing. Letting Vaulthalla Desktop connect from other computers asks for
[an approval](/devices#approvals-which-prompt-appears-when) on this Mac. Lowering a protection, such as asking fewer people for a second step at sign-in, has to
be done in the web console. So do keeping deleted vaults or the history for less time, changing how long the trash keeps
files, and turning on passkeys, which belong to the console's address.

A server that was in use before the guide existed doesn't open it by itself.

## Home

Your servers at a glance, and what needs you:

- **Totals**: how many nodes are online, and the vaults, storage used and open sync conflicts they report. A figure no
  node has reported yet says "not available", never zero.
- **Needs attention**: a server that no longer accepts this Mac or needs pairing again, one that can't be reached or
  needs a newer Vaulthalla, and the errors and warnings online nodes report that nobody acknowledged or silenced. Click
  one to go where you can deal with it.
- **Servers**: each node with its connection, health, vaults and storage. Click one to open it; **All Nodes** has the
  full cards.

With nothing paired yet, Home says how to start: **Add Node…**, and **Pair This Mac…** for a server you saved but
haven't paired. :kbd[⌘+R] asks every online node again.

## All Nodes

A live dashboard over every paired node:

- **Totals**: nodes and their health, storage used, vaults, open sync conflicts, S3 spend this month, and key backups.
- **Needs attention**: findings across every node, most severe first. See [Health findings](/health).
- **One card per node**, with its storage, vaults and activity. A card's menu has **Add to Favorites** (listed first in
  the menu bar), **Rename…** and **Report a Problem…**.
- **Linked servers**: each node's links to other servers, with **Link Servers…** in the header. See
  [Link two servers](/linked-servers).

A node that needs attention says why on its card: "Needs pairing again", "Not reachable from this Mac right now", or
which side needs a newer Vaulthalla.

## Overview

The node's health and what Desktop knows about it:

- **Health**: the node's findings under **Needs attention**, a **Silenced** list, and the **Runtime**, **Filesystem**,
  **Storage** and **Activity** pages from the toolbar. Acknowledge, silence and the finding's remedies are described
  in [Health findings](/health).
- **Connection**: how this Mac reaches the node, the round trip and live throughput, and why a better route wasn't
  used. **Test Connection** checks every address again. **Automatic tuning** adapts upload part sizes to the link;
  off, uploads send 67.1 MB parts, two at a time.
- **Node**: its address, server key, Vaulthalla version and how this Mac is paired. **Rename…** changes the name
  shown here only.
- **Devices**: how many devices are paired with your account, and **Pair Another Device…**. See
  [Devices and approvals](/devices).
- **Key Backup From This Mac**: the vaults whose keys this Mac backs up to 1Password without asking, and
  **Stop Backup…**. See [Key backup from this Mac](/recovery-keys#key-backup-from-this-mac).

Without the server's permission to view stats, the health part says so; the rest still shows. Server side:
[Web Console Workflows](https://vaulthalla.io/docs/server/web-console).

## Files

The **Vault** pop-up at the left of the toolbar, beside back and forward, names the vault you're in; choose another
vault there, or from **Node › Vault** (:kbd[⌃+⌘+1] to :kbd[⌃+⌘+9]). A node with one vault opens it, and Files
reopens the vault you last used. With several vaults and none chosen yet, Files lists them to pick from, with
**Open Vault by ID…** for a vault a role reaches that the list doesn't show.

Browse vault files the way Finder shows them: as **icons**, as a **list**, in **columns** or in a **gallery**, from
the view switcher in the toolbar. Files starts on icons and keeps the view you pick, for every node, the next time
you open it. The folder you're in and what you selected stay put when you switch views.

- **Columns** list each folder from the vault root down to the one you're in. Click in any column to go there; a
  selected folder's contents open in the next column and a selected file's preview after the last one.
  :kbd[→] opens the selected folder and :kbd[←] goes back up.
- **Gallery** shows the selected file large inside the window, with the folder as a filmstrip under it. The picture
  is the server's preview, never the original file, and is fetched only for the file you see and the ones beside
  it. Files without a preview show their icon. :kbd[←] and :kbd[→] move along the strip. A video plays right on
  the stage, streamed from the server.
- **Slideshow:** the play button at the right of the gallery's file name shows the folder's pictures one after
  another, in the gallery's order, and the pop-up beside it sets how long each one stays (2, 3, 5 or 10 seconds; Files
  remembers your choice). The full-screen button, or :kbd[⌥+⌘+Y], plays it in full screen with its own controls,
  which fade while it plays until you move the pointer. Pictures are photos, RAW photos and PDFs the server makes a
  preview of; folders, videos and files without a preview are skipped. Like Quick Look's, the slideshow starts over
  after the last picture. It uses the same server previews as the gallery and fetches only the pictures before and
  after the one shown. Clicking or moving to another file yourself pauses it, and so does switching to another
  window or app. While it plays, :kbd[Space] pauses it and :kbd[←] and :kbd[→] go to the previous or next picture.
  :kbd[Esc] leaves full screen, back in the gallery on the picture you were looking at.

**Info** at the right of the toolbar, or **View › Show Info** (:kbd[⌥+⌘+I]), opens a sidebar beside any of the four
views with what the server knows about the selection: a preview, the name, kind, size, created and modified dates,
path, vault and node. A video or audio file adds its duration, resolution, codecs and frame rate, which the server
reads from the file for accounts allowed to download it. Several selected items show their count and total size;
with nothing selected, the sidebar describes the folder you're in. It starts closed; Files then remembers whether you
left it open and how wide you dragged it. It loads details only while it's open, never downloads the file to do so,
never moves the selection, and steps aside while the window is too narrow for it. On a server newer than 1.35.0,
a photo adds its dimensions and, when the file records them, the camera, lens, when it was taken (by the camera's
clock, as written), exposure, aperture, ISO and focal length.

The trackpad works as in Finder and follows your choices in **System Settings › Trackpad**:

| Gesture | In Files |
| --- | --- |
| Force click a file | Quick Look (or tap with three fingers, if that's your Look Up setting) |
| Force click a name | Rename |
| Pinch | Bigger or smaller icons; zoom in the gallery |
| Smart zoom (double-tap with two fingers) | Zoom the gallery in and back |
| Swipe between pages | Back and forward through folders |
| Swipe left or right with two fingers | Next or previous file in the gallery; scroll the columns |
| Click with two fingers | The context menu |
| Hover or force click while dragging onto a folder | The folder springs open |

The keyboard works as in Finder, in all four views:

| Shortcut | In Files |
| --- | --- |
| :kbd[Space] or :kbd[⌘+Y] | Quick Look |
| :kbd[⌘+↓] or :kbd[⌘+O] | Open the selected folder, or Quick Look the selected file |
| :kbd[⌘+↑] | The enclosing folder |
| :kbd[⌘+\[] and :kbd[⌘+\]] | Back and forward |
| :kbd[Return] | Rename the selected item |
| :kbd[⌘+D] | Duplicate |
| :kbd[⌘+C], :kbd[⌘+V] | Copy, and paste a copy into the folder you're in |
| :kbd[⌥+⌘+V] | Move the copied items into the folder you're in |
| :kbd[⌘+⌫] | Delete, after you confirm |
| :kbd[⇧+⌘+N] | New folder |
| :kbd[⇧+⌘+.] | Show or hide hidden files |
| :kbd[⌥+⌘+Y] | In the gallery, play a slideshow in full screen |

Finder's :kbd[⌘+1] to :kbd[⌘+4] for the views aren't used here: in Desktop they choose among your nodes. Use the view
switcher in the toolbar.

Preview files with Quick Look (:kbd[Space]), and drag files to and from Finder. Quick Look never downloads a large
file just to show it:

- **Videos** (MP4, MOV and others) play in place, streamed from the server with seeking. A format this Mac can't
  play is converted on the server first, which needs the optional `vaulthalla-preview-media` package there; long
  videos take a while. In the gallery, **Convert for Playback** starts that conversion.
- **Camera RAW photos** (RW2, CR3, NEF, ARW, DNG and others), large images, and videos among several selected files
  show the server's large preview at once. A RAW file already downloaded in this session opens at full quality.
- **Small files** (up to 64 MB) are downloaded to a private temporary folder and shown in full, as before; nothing
  over 1 GB is downloaded for a preview.

Thumbnails, posters and RAW previews come from the server, so they need a server that makes them. When it can't,
the file shows its icon and Quick Look says why.
**Upload**, **New Folder**, **Rename**, **Download** and **Delete** work as in the web console. The **Transfers**
panel follows uploads and downloads; on servers 1.20 or later uploads resume after a dropped route, **Retry** or a
quit. An upload from an external drive that is disconnected shows "Waiting for" the drive without holding up other
transfers, and resumes where it stopped once the drive is back. **Recovery History…** lists a vault's snapshots and file versions: plan a restore, then run it. Server side:
[File Recovery](https://vaulthalla.io/docs/server/vaults/recovery).

### Upload over a file that is already there

If a name is taken, Desktop asks once for the whole upload (servers from 1.44 on; an older server refuses the file):

- **Replace** puts your file in its place, if your role may overwrite. The window says where the content that is there
  goes: usually to the trash, for as long as the vault keeps deleted files; with local versioning on, it stays as an
  earlier version.
- **Keep Both** uploads yours under a free name, such as `Budget (2).xlsx`.
- **Cancel** uploads nothing.

The window also says what is known of your file: that it holds the same content (then nothing is sent), that it is an
earlier version of the file on the server, or that its own date is older. These are warnings; the choice is yours.

**Replace and Don't Ask Me Again** is remembered for your account, on every Mac and in the web console; Transfers then says
what was replaced. You are still asked when the trash can't keep the old content. To be asked again, turn on **More ▸ Ask
Before an Upload Replaces a File**. **Keep Earlier Versions in This Vault** switches local versioning on, if you may change the
vault. Vaults that keep versions never ask.

Finder keeps both versions of a file as before.

### Bring back a deleted file

On servers from 1.44 on, a deleted or replaced file waits in its vault's trash, 24 hours unless the vault or the server is
set to another time. **More** (or a right-click in an empty place) › **Show Trash…** lists what waits, with the time each
file has left.

- **Restore** puts a file back where it was. If another file has its name by now, it comes back beside it.
- A file whose content is only in a bucket is downloaded by the server first, at the price shown. An archived one is
  back at once, but has to be fetched from the archive before it opens.
- What a file held before it was replaced can be **Put Back** into the file, or restored beside it.
- **Delete for Good…** and **Empty Trash…** end the wait, on the server and in every bucket.

How long a vault's files stay, and how much of the server's disk they may take, is in the vault's settings under **Trash**. A
vault without a time of its own follows the server's. The server's time and size, what the trash takes of its disk and
of its buckets, and a button to empty each vault's trash are in **Overview › Storage**, under **Disk and trash**. When the
server runs low on disk space, that page says so, and you get a notification.

### Files on the server's disk

A server on 1.41.0 or later can leave files of an S3 vault in the vault's buckets and off its own disk. This is about the
**server's** disk. Finder's **Keep Downloaded** is about this Mac's, and neither changes the other.

Files marks a file that is only in the buckets with a cloud, and what the server always keeps with a disk. **Info** says
whether the server has the file and what each bucket has of it: up to date, an older version, archived or missing.

Choose these in the context menu or under **More** in the toolbar, for a file, a folder or up to 100 items:

| Command | What it does |
| --- | --- |
| **Keep on Server…** | Downloads what is missing from the buckets to the server and keeps it there. First you see how much, from which bucket, the list price and whether it fits. |
| **Stop Keeping on Server…** | Takes the setting back. Nothing is deleted now. |
| **Free Server Space…** | Deletes the server's copies of files the buckets have. First you see what can go, what stays and why. Kept files stay. |

Nothing starts before you confirm. The work then runs on the server, one job per vault at a time. **Stop** ends it after the
current file. You can close the sheet: the current item goes on, and items after it aren't started. If somebody else's job
runs, the sheet shows whose it is and how far.

Files whose other copies are all archived stay on the server unless you turn on **Also free files whose other copies are all
archived** and type the vault's name. Opening such a file later takes a restore on the server first (`vh fs restore`).

**In a hybrid vault** (servers from 1.44.0 on) you choose instead how each file and folder at the top of the vault is
stored. Everything in a folder is stored as the folder is.

| Command | What it does |
| --- | --- |
| **Store on Disk…** | The files are on the server's disk and in the bucket. What isn't on the server is downloaded; first you see how much, the list price and whether it fits. |
| **Store in Cloud…** | The files leave the server by themselves once the bucket is proven to have them. The only copy is then at the provider. First you see what downloading them again costs, and whether opening one takes a restore. |

A cloud marks what is stored in the cloud. **Vault Settings › Server Space** sets how new files and folders at the top are
stored, and shows what is still to leave the server and why. A vault becomes hybrid when you create it, or later in the web
console or with `vh vault sync hybrid`.

**Opening or downloading a file that is only in the buckets** takes longer: the server downloads the whole file from a
bucket before it sends the first byte, and the provider may charge for that. Above 100 MB Desktop asks first. While it
waits, Quick Look and **Transfers** say so. If you close them, the server's own download goes on. Browsing a folder,
thumbnails, **Info** and moving through the gallery or Quick Look never cause such a download: a file without a finished
preview shows its icon, and a video has a **Get It and Play** button.

How much of a vault is on the server, and the most it may take there, is in **Vault Settings › Server Space**. Your account
needs to be allowed to edit the vault, and its vault role to start a sync when something is downloaded. On older servers
Desktop looks as before.

## Vaults

The node's vaults with their storage backend, quota, encryption and key versions. **New Vault** creates one on a
local disk or on an S3 or R2 bucket, which Vaulthalla can create, adopt or bind by name, with a storage class. A
mirrored vault's inspector says "Mirrored with *server*"; deleting one asks what happens to its copy (see
[Mirrored vaults](/mirrors#delete-a-mirrored-vault)). A mirrored vault's owner is an account of the server it is
mirrored from: the **Owner** column and the inspector show that server's name in a small pill next to it. **New
Vault**'s **Owner** lists only this node's own accounts besides yours. When you are a super admin and the node has
not chosen a pricing source yet, a new S3 vault also asks where the server may get storage prices from: **Full
Sovereignty** (preselected) or **Sovereignty with Cloud Fallback** (see [Cost](#cost)); nobody else is asked, and the
vault is created either way. Server side: [Vaults](https://vaulthalla.io/docs/server/vaults)
and [S3 And R2 Vaults](https://vaulthalla.io/docs/server/vaults/s3-r2-vaults).

**Open in Web Console**, in a vault's inspector and context menu, opens the vault there in your browser, on nodes that say
where their web console is (Vaulthalla 1.44 or later).

**Settings…** in a vault's inspector (or **Vault Settings…** in its context menu) opens the vault's settings:

| Tab | Settings |
| --- | --- |
| **General** | Name, description, quota, slug, FUSE folder name, and whether the vault is active. |
| **Storage** (local vaults) | On servers from 1.42.0 on: where the files are, and **Add a Bucket…** (see [Give a local vault a bucket](#give-a-local-vault-a-bucket)). |
| **Storage** (S3) | Storage tier and encryption before upload. Turning encryption on or off over a bucket that already holds objects asks you to accept the server's waiver. On servers from 1.41.0 on this tab also shows the vault's bucket, and with several it is called **Buckets** (see [A vault in several buckets](#a-vault-in-several-buckets)). |
| **Server Space** (S3) | On servers from 1.41.0 on: how much of the vault is on the server's disk, how much is kept there, the job that runs now with **Stop**, and the limit: the most the vault may take. Above it, the files that weren't opened for the longest time leave the disk. When the limit can't be met, it says what has to stay and why. For a hybrid vault: how new files and folders at the top are stored, and what is still to leave the server. See [Files on the server's disk](#files-on-the-servers-disk). |
| **Sync** (S3) | Scheduled sync, strategy, interval, remote index age and request guardrails, and what happens when a file changed on both sides. On servers from 1.44.0 on, only a vault whose bucket shows the files under their own names has that last one. |
| **Recovery** | The mode, **Keep replaced versions for** under provider versioning, **Cancel unfinished uploads after**, the snapshot quota, local versioning and the versioning cost alert. |

**Cancel unfinished uploads after** applies to S3, R2 and Backblaze B2 vaults on a bucket Vaulthalla manages or
adopted: the provider discards the parts of an upload left unfinished for that many days (1–365; Vaulthalla starts
with 7). **Off** keeps those parts in the bucket, billed as storage, until someone deletes them. Under the setting,
Desktop shows whether the server has applied it to the bucket yet and, if not, the server's reason (the server applies
it on its own once it can).

Each tab saves on its own and sends only what you changed, as the account this Mac is paired with: that account's
permissions and the server's checks apply. Turning provider versioning on shows the estimated monthly cost first, and
a shorter retention asks you to confirm in the server's words. A failed or cancelled save leaves your edits in the
form and the saved settings as they were. A setting the vault's type, your role or the node's Vaulthalla version
doesn't allow says why. Pointing a vault at another bucket or credential, transferring ownership and custom request
limits stay in the web console. Server side: [File Recovery](https://vaulthalla.io/docs/server/vaults/recovery).

### Give a local vault a bucket

A local vault keeps its files on the server's disk only. On a server with 1.42.0 or later it can get a bucket at AWS,
Cloudflare or Backblaze: the bucket receives every file, encrypted, and the vault becomes an S3 vault. The files stay on
the server's disk too, until you free their space.

:::steps

### Back up the vault's key

Without a backup nobody could read the bucket if the server were lost, so the server doesn't start without one. Back the
key up in [Recovery Keys](/recovery-keys). If it is missing, the sheet says so and opens that page for you.

### Open Vault Settings › Storage

Choose **Add a Bucket…**. A local vault's context menu has **Storage…**, which opens the same tab.

### Choose the bucket

Choose a provider credential, or **New Credential…** to add one here, for example
[AWS with IAM Roles Anywhere](#credentials). Then name a bucket that is empty and that no other vault uses, and choose
its storage tier.

### Read what it means, then start

**Continue** shows what is uploaded, what an archive tier means and what is known about the cost. Nothing is sent
until you choose **Start** and [approve it on this Mac](/devices#approvals-which-prompt-appears-when).

:::

The server does the work, so you can close the window or quit Vaulthalla. **Vault Settings › Storage** and the vault's
inspector show the files and bytes uploaded, the rate and the time left. The vault stays in use meanwhile. When every
upload is checked, the vault starts to use the bucket in one step.

| Button | What it does |
| --- | --- |
| **Stop…** | Before that step only. Type the vault's name. The vault stays as it was, on the server only, and the server deletes what it uploaded. |
| **Resume…** | After a failure, which the tab explains. Goes on with what is uploaded already. |

:::callout[Archive tiers cost time and money to read]{variant="warning"}
In **Glacier Flexible Retrieval** and **Glacier Deep Archive** a file whose only copy is in the bucket can't be opened
until it is restored on the server (`vh fs restore`). That takes hours, and AWS bills it. While a file is on the server's disk too, it opens at
once. AWS bills every file for a minimum time (90 days, or 180 in Deep Archive), also when you delete it, change it or
stop the upload.
:::

If the server can't work out the cost, it starts only when you accept that. The archive tiers have no price in Vaulthalla's
own catalog, so expect the question there. A super admin of a server without a pricing source is also asked for one.

The server refuses to start while the vault's keys are being rotated, or while the server still converts files that an
old version stored. The sheet says which it is and what to do.

#### One AWS credential for several vaults

A credential with IAM Roles Anywhere has a role in AWS, and the setup allows that role one bucket. AWS refuses any other.
When you choose such a credential for another bucket, the sheet says so and offers two ways:

- **Set Up a Credential for This Bucket…** opens the same setup in AWS with the bucket's name filled in. The new credential
  has its own role. The setup can create the bucket too, and does when there is none of that name.
- **Allow it on the credential you have** shows the policy to add to the role, a link to the role in AWS, and the same as an
  AWS CLI command. The policy is added beside the one the setup made, so the other buckets stay allowed. If you delete the
  setup's stack one day, delete this policy from the role first.

Setting up the same credential again with another bucket doesn't add that bucket. It makes a second role that reaches the
new bucket only.

Afterwards the vault uses the server's strategy for new S3 vaults, normally **Cache**, and every file is still on the
server's disk. See [Files on the server's disk](#files-on-the-servers-disk) to free space, to set a limit or to keep
files there for good. Your account needs to be allowed to edit the vault and to rotate encryption keys.

### A vault in several buckets

A server on 1.41.0 or later can keep a full copy of a vault in up to four buckets, for example Backblaze B2 beside AWS.
Every bucket gets every file, encrypted. If one is lost, the vault goes on with the others. The vault must be encrypted
with opaque object names. On older servers Desktop shows the one bucket as before.

**Vault Settings › Buckets** shows each bucket: how many of the vault's files it holds, its last sync, its access, the
storage tier of new files, and when files are read from it. A bucket that is behind says what its files wait for.

| Button | What it does |
| --- | --- |
| **Add a Bucket…** | Choose a provider credential and an empty bucket. **Check and Estimate** lists the bucket and shows what is uploaded, what has to be downloaded first and what that costs once, at list prices. Nothing is sent until you choose **Add Bucket**. The short name you give it can't be changed later. |
| **Sync Now** | Syncs this bucket only. |
| **Pause…**, **Resume** | A paused bucket gets no request at all. Uploads and deletes wait until you resume. |
| **Settings…** | The storage tier of new files, and whether this bucket is read first, last or by price. |
| **Remove…** | Shows the server's report: what only this bucket has and what is in the way. You can have such files downloaded to the server first. Then type the vault's name. The bucket and everything in it stay as they are, and the provider keeps billing it until you empty it there. |

While a bucket is being removed, the tab shows how far it is. **Keep the Bucket…** ends it. If it stops, **Resume…**
opens the report again with what you chose before.

**Add Bucket**, **Remove Bucket** and **Keep the Bucket** ask for [your approval on this Mac](/devices#approvals-which-prompt-appears-when).
Your account needs to be allowed to edit the vault and to rotate encryption keys.

Some things stay on the server's command line, and Desktop shows the command: changing a bucket's access
(`vh vault remote access`) and restoring archived files (`vh fs restore`). Moving a vault off its last bucket is done in
the web console or with `vh vault remote detach`.

With several buckets, provider versioning, its cost alert and **Cancel unfinished uploads after** aren't offered, and a
**Mirror** vault must use **Keep local**. Deleting the vault leaves all of its buckets as they are. Server side:
[S3 And R2 Vaults](https://vaulthalla.io/docs/server/vaults/s3-r2-vaults).

:::callout[Backblaze B2 keeps deleted files]{variant="warning"}
Backblaze only hides deleted files and keeps billing them. After you add a Backblaze bucket, open its lifecycle settings in
the Backblaze console and add a rule: prefix `o/`, delete 1 day after hiding. Never use a rule for the whole bucket or
for `.vaulthalla/`.
:::

## Credentials

How the node signs in to upstream S3 and R2 providers, which S3 vaults use to reach their bucket. **Add
Credential…**, **Edit…** and **Delete…**. The server never sends a secret back once it is saved. Server side:
[S3 And R2 Vaults](https://vaulthalla.io/docs/server/vaults/s3-r2-vaults).

An AWS credential signs in with **IAM Roles Anywhere** by default: the server uses a certificate and temporary
credentials, and no access key is created or stored. Enter a name and the bucket, turn on **Create this bucket in AWS**
if you need a new one, and choose **Set Up in AWS**. Your browser opens the AWS console with everything filled in.
Create the stack there, copy **SetupCode** from its **Outputs** tab and paste it into the sheet. **Use the AWS CLI
instead** has the same setup as commands.

To convert an AWS access key, open it with **Edit…**, choose IAM Roles Anywhere and do the same. Its vaults keep using
it, and the server deletes the stored secret. A server whose version doesn't have this offers access keys only. Server
side: [AWS With IAM Roles Anywhere](https://vaulthalla.io/docs/server/vaults/aws-roles-anywhere).

## Shares

The node's share links. **New Share Link…** here, or **Share Link…** in the context menu of a file or folder in Files, opens
one form that asks:

| | |
| --- | --- |
| **What do they get?** | **Just the download**: the file, or the whole folder as one ZIP file, with no list of what is in it. **Browse and download**: they look through the folder and take what they like. **Let people upload**: they put files into the folder and don't see what is in it. |
| **Who can open it?** | **Anyone with the link**, or **Only people I name**. Type or paste one address or many. Each of them gets a one-time code by email. |
| **Expires** | 30 days from now. Move the date, or turn it off for a link that works until you revoke it. |
| **Limit the number of downloads** | After that many the link gives nothing more. |
| **Share through** | The address the link has: one of this node's own, or one of a [linked server](/linked-servers#let-one-server-hand-out-the-others-links) that hands out its links, for example when only that one can be reached from the internet. The files still come from this node, or go to it when people upload, so it has to be on. |

Under the address you read whether links open there, as the node checked it. A linked server may have a quota for what it passes
on: when a download is bigger than what is left of it, the form says so with the numbers. You can make the link all the same.
The last line of the form says what happens when
somebody opens the link. **Open It as They Do** shows you once it's made. Copy the link then: its address isn't shown again.

**Change…** opens the same form for a link that exists. It stays the same link, unless you let it open at another address:
then it gets a new one, and the one people have stops working. **Replace Link…** does that at the same address, and
**Revoke…** ends the link.

Select a link to see its downloads: who, how far, how fast, and why one stopped. **Complete** means that every byte was sent.
Whoever made the link is [notified](/menu-bar#notifications) when somebody has all of it, or when a download stopped half an
hour ago and hasn't gone on.

When the server that hands a link out has no room for a download, it refuses it before it starts. The link then shows **Refused:
no room**, and its inspector says how much was needed, how much was left, from when there should be room, and the reference that
helps that server's admin find it. You are notified, too. **Stopped by *server*** means that an admin there ended the link: it
opens again when they allow it, or when you let it open somewhere else with **Change…**.

Addresses, linked servers and downloads need Vaulthalla 1.44 or later on the node. An older one makes the same links; Desktop
asks once for its web address if nothing else says it. Server side:
[Sharing](https://vaulthalla.io/docs/server/sharing).

## Access

Users, groups and roles, with an editor and an inspector for each. On a node that mirrors another server's vaults,
that server's people are listed too, with its name in a pill: they stand for their owners on the mirrored vaults,
can't sign in here, and aren't offered for groups, roles or vault ownership. One the server knows only by number
reads "User 3". Server side:
[Users, Groups, And Roles](https://vaulthalla.io/docs/server/admin/users-groups-roles).

## Sync

What the node's sync is doing, live, for every vault with a bucket this account may see. While something runs, the sidebar
shows a dot on **Sync** and how far it is, and the [menu bar icon](/menu-bar#the-icon) carries an arrow. When a file could
not be sent, or nothing moves any more, both show an exclamation mark instead.

**A running sync** has a card of its own:

- files and bytes done of the total, the current speed, and each file on its way with its own progress
- the time left, as a range. The last large file of a sync goes alone and is slower than several together. The estimate
  counts that in, and the card says so.
- a file that failed, as soon as it fails, with the reason, and an upload that is sending a part again, with the time it
  goes
- what waits, and when the next round is due

**Copies** shows how much of each vault every bucket holds in its current version, the last full sync, and what says so:

- solid green: the provider confirms it, by its own list or by the checksum it answered the upload with
- hatched: only the server's records say so

**Show Which** lists the files a bucket lacks and why. Looking costs no request to a provider.

File names appear only where the account's vault role lets it look, and a vault behind an
[identity check](/security#identity-checks-on-your-nodes) shows its totals without names until you pass it. Server side:
[Sync](https://vaulthalla.io/docs/server/vaults/sync).

## Sync Conflicts

Files whose copy in the vault and copy in the S3 bucket diverged. **Compare** them, then choose **Keep Local** or
**Keep Remote**, one at a time or for a selection. Server side:
[Sync](https://vaulthalla.io/docs/server/vaults/sync).

## Cost

Storage and transfer cost by vault and backend, the ledger, cost alerts (**Acknowledge**) and budget policies
(**Edit Budget…**). Figures are the server's estimates, not provider invoices. Server side:
[Cost Control](https://vaulthalla.io/docs/server/cost-control).

**Price Catalog** (servers with a pricing source policy) shows where the server may get storage prices from, whether
pricing is administratively disabled, and the price catalog's state: current, stale or unavailable, with the server's
reason. **Full Sovereignty** uses only price sources inside your trusted network, nothing from Vaulthalla Cloud;
**Sovereignty with Cloud Fallback** adds Vaulthalla Cloud's signed price catalog as a source. A super admin can choose
or change it here. Choosing a source turns on no budget and no enforcement. Server side:
[Pricing Source](https://vaulthalla.io/docs/server/reference/configuration#pricing-source).

## S3 Gateway

The node's S3-compatible endpoint: scoped keys with budgets (**Create Key…**; the secret is shown once), the buckets
it serves, and client setup. Server side: [S3 Gateway](https://vaulthalla.io/docs/server/s3-gateway).

## Email

How the node sends email, and who gets it. Only super admins see it.

You can change it from here on a node with Vaulthalla 1.44 or later, if this Mac is paired with full access and connected
directly. Your account's rights decide, and nothing has to be approved in the web console. The node keeps a record of
every change in its [audit trail](https://vaulthalla.io/docs/server/admin/audit-trail).

- **Set Up Email…** asks for the sender's name and address, who gets the first notices, and the provider.
- **Amazon SES** signs in with IAM Roles Anywhere, with the same steps as an [AWS credential](#credentials): **Set Up in
  AWS** opens AWS with everything filled in, you create the stack there and paste its **SetupCode**. AWS then lets the node
  send email and nothing else, and no secret is stored. An access key works too, but it never expires.
- **Resend** takes an API key. The node gets it once and never shows it again.
- **Who gets what** sets who receives alerts, the weekly recap and security notices. The node doesn't email the people
  you remove.

On an older node, Email shows the settings, sends a test and lists recent email, and **Open Notifications** takes you to
the web console to change them.

**Send Test Email** sends one email and shows what the provider answered. If it wasn't sent, Desktop says what to do:

| It says | What to do |
| --- | --- |
| The sender isn't verified | Verify the address or its domain with the provider, in the region the node uses. |
| The SES account is still in the sandbox | Ask AWS for production access. Until then SES sends only to verified addresses. |
| The provider doesn't accept the key | Make a new key and save it here. |

## What Desktop does not replace

Desktop is a client of the node's own operations, not a second admin system. The web console remains the page share
recipients open, and the server's installation and HTTPS setup (`vh setup …`) stay with the `vh` CLI on the server.
