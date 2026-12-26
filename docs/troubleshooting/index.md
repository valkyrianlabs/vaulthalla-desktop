---
title: Troubleshooting
navTitle: Troubleshooting
description: Fix an unreachable node, Finder consent that won't finish, a lost sign-in, open at login, notifications and pairing problems, file a problem report, and uninstall Vaulthalla Desktop.
order: 90
status: published
tags:
  - troubleshooting
  - finder
  - uninstall
---

# Troubleshooting

Start with what the app says: every error names the node and, where it can, the reason in the server's words. A
node's **Overview** has the Connection panel and the node's own [health findings](/health).

Find your symptom below. Each feature page also ends with its own problems: [Pairing](/getting-started/pairing#if-pairing-doesnt-finish),
[Devices](/devices#if-it-doesnt-work), [Linked servers](/linked-servers#if-linking-doesnt-work),
[Mirrored vaults](/mirrors#if-something-doesnt-work) and [Recovery keys](/recovery-keys#if-it-doesnt-work).

:::toc[On this page]{depth="2" theme="compact"}
:::

## A node is unreachable

::docs-table[Connection problems]{kind="problems"}
| Symptom | Cause | Fix |
| --- | --- | --- |
| Pairing says nothing answered at the address | The node accepts devices from other machines only once a super admin turns on remote connections, or a firewall blocks port `36972`. | Run `vh device remote enable` on the node, or turn on **Allow remote connections** on its Devices section. Check that this Mac can reach port `36972`. See the server's [Paired Devices](https://vaulthalla.io/docs/server/admin/devices). |
| Add Node finds no server on this network, and says "Vaulthalla can't see your local network" | macOS hasn't allowed local network access. | Allow it in **System Settings › Privacy & Security › Local Network**, or enter the server's address instead. |
| A paired node shows offline | No address the node advertises works from here right now. | Open its Overview and choose **Test Connection**: it checks every address and says why a better route wasn't used. |
| A node answers with another server key and is refused | On purpose: Desktop talks only to the key it pinned. | If the server really was reinstalled with a new key, every device has to pair again. |
| "Needs a newer Vaulthalla on the node" or "Needs a newer Vaulthalla Desktop" | The two no longer share a protocol version. | Update the side the message names. |

## Finder shows no vault

::docs-table[Finder problems]{kind="problems"}
| Symptom | Cause | Fix |
| --- | --- | --- |
| Settings › Finder says **Turn on Vaulthalla in System Settings** | macOS shows nothing until you allow Vaulthalla. | Turn it on under **System Settings › General › Login Items & Extensions › File Providers**. Settings › Finder links there. |
| A vault is **Stuck waiting for approval** | macOS enabled one vault and left another waiting, with nothing in System Settings to approve. | Choose **Add Again** in the vault's inspector in Vaults, or on its row in Settings › Finder: removing and adding it brings it up allowed. |
| Changes made elsewhere don't show while Vaulthalla is closed | The background item is off, isn't running, or macOS refused to register it. | Settings › Finder says which, and opens Login Items, where you turn it back on. Vaulthalla 0.12.0 and earlier never registered it on a first install; later versions do as soon as a vault is in Finder. |
| A vault disappeared from Finder | The server stopped this Mac opening it, or the node was removed. | Look under **Removed from Finder** in Settings › Finder for the reason. Edits that weren't uploaded yet were moved aside, not deleted. |
| A vault says **Removed outside Vaulthalla** or **Turned off outside Vaulthalla** | It was removed from Finder or turned off without Desktop, for example in Finder or with a command-line tool. | Choose **Add to Finder Again** or **Add Again** in the vault's inspector in Vaults. |
| A vault says **In Finder** but isn't in Finder's sidebar | It was taken out of the sidebar only; it is still in Finder. | Show it again with **Finder › Settings › Sidebar**, or drag it into **Favorites** from **Drag to Favorites** in the vault's inspector. |

:::details[Finder misbehaves after running a build from source]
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
:::

## Signed out of a node

::docs-table[Sign-in problems]{kind="problems"}
| Symptom | Cause | Fix |
| --- | --- | --- |
| "*node* revoked this Mac" or "*node* needs pairing again" | The node no longer accepts this Mac's key: someone revoked it there, or the key is gone. | Pair again from the node's page, or with **Node › Pair This Mac…**. |
| Every node signed out after quitting | **Keep me signed in on this Mac** is off in Settings › General. That is its purpose. | Turn it on if this Mac is yours. |
| Every node needs pairing after a Keychain reset | Device keys live in your Keychain. | Pair each node again, and give each AI app its own pairing again. |

## A file that is only in the vault's buckets

::docs-table[Files in the buckets only]{kind="problems"}
| Symptom | Cause | Fix |
| --- | --- | --- |
| A file with a cloud mark takes long to open | The server downloads the whole file from a bucket first. | Wait; closing Quick Look doesn't stop the server. To have it at once next time, choose **Keep on Server…**. |
| A file set to **Only in the Bucket** is still on the server | It leaves after the next look, once every bucket is proven to have it. One that was opened stays for a day, and for a week after a restore from an archive. | **Vault Settings › Server Space** gives the reason. When nobody agreed to archived copies, choose **Only in the Bucket…** again and type the vault's name. |
| "The server's disk has no room for it" | The vault may not store that much more on the server. | Choose **Free Server Space…** on other files, or raise the vault's quota. |
| "The vault's cost limit stopped the server from downloading it" | The request budget of the vault leaves no room for the download. | Wait for the next period, or raise the budget. |
| "This file is archived in cloud storage" | Every copy in the buckets is in an archive tier. | Restore it on the server first: `vh fs restore`. |

## Menu bar, login and notifications

::docs-table[Menu bar problems]{kind="problems"}
| Symptom | Cause | Fix |
| --- | --- | --- |
| **Open at login** is disabled with "This build can't be a login item." | A defect in version 0.7.0. | Update to 0.7.1 or later (**Check for Updates…** in the app menu). It then turns open at login on once. |
| **Open at login** is disabled and there is no such line | **Show Vaulthalla in the menu bar** is off; open at login needs the menu bar item. | Turn the menu bar item back on in Settings › General. |
| "macOS is holding it back until you allow it under Login Items" | Vaulthalla was turned off in System Settings. | Choose **Open Login Items…** and turn it back on. |
| No notifications arrive | macOS doesn't allow Vaulthalla's notifications, the node is muted, or that kind is switched off. | Settings › Notifications says if macOS turned them off, with **Open System Settings…**. Check the node's mute and the switch for that kind. |
| A finding doesn't badge or notify | Someone acknowledged or silenced it. | See it in the **Silenced** list, or with its state line, on the Overview. **Turn Back On** if you want it back. |

## Report a problem

Choose **Help › Report a Problem…**, **Report a Problem…** on a node's card in All Nodes, or **File a Report…** from a
finding's menu on All Nodes. Desktop builds a report from the finding, the node's version and health, this app's
version and settings, and its own log from the last 15 minutes. Names of nodes, vaults, people and devices,
addresses and ids are replaced with labels before you see it, and file contents, file names, keys, tokens, passwords
and pairing codes are never collected.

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
