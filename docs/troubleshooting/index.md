---
title: Troubleshooting
navTitle: Troubleshooting
description: Fix an unreachable node, Finder consent that won't finish, a stale Finder extension, a lost sign-in, file a problem report, and uninstall Vaulthalla Desktop.
order: 90
status: published
tags:
  - troubleshooting
  - finder
  - uninstall
---

# Troubleshooting

Start with what the app says: every error names the node and, where it can, the reason in the server's words. A
node's **Overview** has the Connection panel and the node's own health findings.

:::toc[On this page]{depth="2" theme="compact"}
:::

## A node is unreachable

- **Pairing says nothing answered at the address.** The node only accepts devices from other machines once a super
  admin turns on remote connections (`vh device remote enable`, or **Allow remote connections** on the node's
  Devices page). Check that this Mac can reach port `36972` on the node through its firewall. See the server's
  [Paired Devices](https://vaulthalla.io/docs/server/admin/devices).
- **Add Node finds no server on this network.** If the sheet says **Vaulthalla can't see your local network**,
  allow it in **System Settings → Privacy & Security → Local Network**, or enter the server's address instead.
- **A paired node shows offline.** Open its Overview and choose **Test Connection**: it checks every address the
  node advertises and says why a better route wasn't used. A node that answers with another server key is refused
  on purpose; if the server really was reinstalled with a new key, every device has to pair again.
- **"Needs a newer Vaulthalla on the node"** or **"Needs a newer Vaulthalla Desktop"**: the two no longer share a
  protocol version. Update the side the message names.

## Finder shows no vault

- **Turn on Vaulthalla in System Settings.** macOS shows nothing until Vaulthalla is on under **System Settings ›
  General › Login Items & Extensions › File Providers**. Settings › Finder links there.
- **Stuck waiting for approval.** macOS sometimes enables one vault and leaves another waiting, with nothing in
  System Settings to approve it. Choose **Add Again** on that vault's row in Settings › Finder: removing and adding
  it brings it up allowed.
- **Changes from elsewhere don't show while Vaulthalla is closed.** The background item is off. Settings › Finder
  says **Keep Finder up to date while Vaulthalla is closed** and opens Login Items, where you turn it back on.
- **A vault disappeared from Finder.** Look under **Removed from Finder** in Settings › Finder for the reason. Edits
  that weren't uploaded yet were moved aside, not deleted.

## Finder misbehaves after running a development build

Builds from source share the app's bundle identifiers, so launching one can make macOS pick its Finder extension
instead of the installed app's. Finder then fails for the installed app. Unregister the build you ran, and check
which copy macOS uses:

```bash
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
"$LSREGISTER" -u /path/to/the/build/Vaulthalla.app
pluginkit -m -v -D -i sh.vaulthalla.app.fileprovider
```

If an old copy is still listed, remove it with `pluginkit -r <path to its .appex>`. Test releases from
`/Applications`, never from a build folder.

## Signed out of a node

- **"<node> revoked this Mac"** or **"needs pairing again"**: the node no longer accepts this Mac's key, because
  someone revoked it there or this Mac's key is gone. Pair again from the node's page or with **Pair This Mac…**.
- **Every node signed out after quitting**: **Keep me signed in on this Mac** is off in Settings › General. That is
  its purpose; turn it on if this Mac is yours.
- **Keys missing after a Keychain reset**: device keys live in your Keychain. Without them every node needs pairing
  again, and so does each AI app's own pairing.

## Report a problem

Choose **Help › Report a Problem…**, or **File a Report…** from a finding's menu. Desktop builds a report from
the finding, the node's version and health, this app's version and settings, and its own log from the last 15
minutes. Names of nodes, vaults, people and devices, addresses and ids are replaced with labels before you see it,
and file contents, file names, keys, tokens, passwords and pairing codes are never collected.

What you read is everything the report holds. Add a note if you like, then **Save…** it or **Copy Summary**. The
report stays on this Mac until you share it yourself.

## Uninstall

:::steps

### Sign out

In Settings › General choose **Sign Out…**. Each node revokes this Mac, its vaults leave Finder and its keys are
deleted. Let uploads finish first: unsynced Finder edits are removed with the vaults. Remove Vaulthalla from your AI
apps in Settings › Agents too.

### Remove the app

Quit Vaulthalla, then drag it from Applications to the Trash. With Homebrew:

```bash
brew uninstall --cask valkyrianlabs/tap/vaulthalla-desktop
```

### Remove its data (optional)

`brew uninstall --zap --cask valkyrianlabs/tap/vaulthalla-desktop` also removes the paired-node registry, settings,
the Finder extension's container and the update downloads: Vaulthalla's folders under `~/Library` (Application
Support, Caches, Containers, Group Containers, HTTPStorages, Preferences and Saved Application State).

:::

`--zap` leaves two things on purpose: device keys in the Keychain ("Vaulthalla" items), and Finder copies under
`~/Library/CloudStorage`, which can hold edits that were never uploaded. Remove them yourself once you are sure. If
the server runs on this Mac, uninstalling Desktop leaves it running; see the server's
[Install On macOS](https://vaulthalla.io/docs/server/macos/installation) to remove it.
