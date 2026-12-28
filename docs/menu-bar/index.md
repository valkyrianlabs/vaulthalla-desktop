---
title: Menu bar and notifications
navTitle: Menu bar
description: The Vaulthalla menu bar icon and panel, the notifications Desktop sends and their actions, opening at login and running in the background.
order: 70
status: published
tags:
  - menu-bar
  - notifications
  - login
---

# Menu bar and notifications

Vaulthalla lives in the menu bar. The icon shows the state of every paired node at a glance, the panel under it
has the totals and what needs attention, and notifications tell you when a node needs you, once per problem.

:::toc[On this page]{depth="2" theme="compact"}
:::

## The icon

The icon shows the worst state across your paired nodes, leaving out nodes whose notifications you muted:

| State | When |
| --- | --- |
| All quiet | Every paired node is online and none reports errors. |
| Warnings | A node reports warnings, and none reports errors. |
| Needs attention | A node reports errors, a node has been unreachable past a short grace period, or a node revoked this Mac. |
| Not reporting | No node is paired yet, or none has answered. Unknown is never shown as quiet. |

The state is carried by the shape of the badge, not by color, so it reads on a light or dark menu bar.
Acknowledged and silenced findings don't count toward it.

At the bottom right the icon shows a running sync, on nodes that aren't muted:

| Sign | When |
| --- | --- |
| Arrow | A node is sending files to a bucket. |
| Exclamation mark | A file could not be sent and waits for the next round, or a sync is stuck: nothing arrived for half a minute. |
| None | Nothing is on its way. The short check every few minutes that finds nothing to send shows no sign. |

The panel's **Syncing** part says which vault it is and how far along.

## The panel

Click the icon to open the panel. From top to bottom:

| Part | What it shows | What clicking does |
| --- | --- | --- |
| Headline | The fleet in one sentence, and when it was last checked. | **Check now** asks every node at once. |
| Totals | Nodes online, storage used, open sync conflicts, and spend this month when a node tracks cost. | |
| Needs attention | Findings across nodes, most severe first. | Opens the place in the app where the finding lives. Its menu has Acknowledge, Silence and the finding's remedies (see [Health findings](/health)). |
| Silenced | Findings someone silenced, with who and until when. | Its menu has **Turn Back On**. |
| Syncing | Only while a node sends files to a bucket, or a file could not be sent: how far each sync is and about how long it still takes, and how many files failed. | Opens the node's Sync page. |
| Nodes | Favorites first, then the rest, each with a status dot and one line. | Opens the node on its Overview, or on the section you last had open on it since Vaulthalla started. Its **More** menu goes to Files, Sync Conflicts, Cost or Devices, and has **Add to Favorites** and **Mute Notifications**. |
| Waiting on you | Only when there is something: vault keys that need backup, a node that needs pairing again, a device asking to pair in a pairing window you opened on this Mac, an update ready to install. | Opens the place that needs you; a pairing request brings the Pair Another Device sheet forward to compare its code. |
| Bottom row | **Open Vaulthalla**, **Add Node…**, **Settings…** and **Quit Vaulthalla**. | |

Everything in the panel is a figure a node reported or a state the app is in. Only the time a sync still takes is an
estimate, and it is the node's.

With the app lock on (Settings › Security) and Vaulthalla locked, the panel shows only **Locked**, **Unlock…** and
**Quit Vaulthalla**, with no node details. See [Identity checks on this Mac](/security#identity-checks-on-this-mac).

## Notifications

Settings › Notifications has a master switch, **Notify me about my nodes**, and one switch per kind:

| Notification | Default |
| --- | --- |
| A node becomes unreachable | On, after two minutes, never while this Mac itself is offline |
| A node is reachable again | On |
| A node revokes this Mac | On |
| A node needs a different version | On |
| A node reports an error | On |
| A node reports a warning worth telling | On (nodes on Vaulthalla 1.28 or later say which) |
| A node reports any other warning | Off |
| A node's errors have cleared | On |
| New sync conflicts | On |
| A lockbox is ready to open | On, only for lockboxes this Mac can open (see [Lockboxes](/lockboxes#notifications)) |
| Somebody downloaded what I shared, or their download stopped or was refused | On, for links and gifts you made; each link has its own switch, too (nodes on Vaulthalla 1.44 or later) |
| A linked server asks about the Proxy Mirror | On, on nodes where you are a super admin (nodes on Vaulthalla 1.44 or later) |

A notification about vault keys that need backup is switched on separately, in
[Settings › 1Password](/recovery-keys#set-it-up).

How Desktop keeps them quiet:

- A problem is announced once, not repeatedly. A finding that clears and returns within 30 minutes counts as the
  same one, and a burst of new findings on one node becomes a single notification.
- Nothing notifies while the window already shows that node.
- Relaunching the app doesn't replay what was already notified.
- A muted node sends nothing and stays out of the icon's state. Mute it under **Nodes** in Settings ›
  Notifications or from its menu in the panel.

A finding's notification has two actions, **Acknowledge** and **Silence for a Day**, which run the same server
command as the panel's menu; the server decides whether your account may do it (see [Health findings](/health)).
Clicking a notification opens the place it is about.

If macOS has notifications turned off for Vaulthalla, Settings › Notifications says so, with **Open System
Settings…**.

## Running in the background

**Settings › General › Menu Bar** has two switches:

| Switch | On (the default) | Off |
| --- | --- | --- |
| **Show Vaulthalla in the menu bar** | Closing the window keeps Vaulthalla running and watching your nodes. The Dock shows it as running. Click its Dock icon to reopen the window. | Closing the window quits Vaulthalla, and nothing watches your nodes while it isn't open. Open at login is unavailable. |
| **Open at login** | Vaulthalla appears in the Dock and menu bar at login with the window closed. It is listed under Login Items in System Settings. | Vaulthalla starts when you open it. |

Vaulthalla turns **Open at login** on once, on its first launch. If you turn it off, in the app or under **System
Settings › General › Login Items**, it stays off. Quit with :kbd[⌘+Q] or **Quit Vaulthalla** in the panel.

The line under **Open at login** says where it stands:

| Line | Meaning |
| --- | --- |
| Starts in the Dock and menu bar with its window closed. | On. |
| Vaulthalla starts when you open it. | Off. |
| macOS is holding it back until you allow it under Login Items. | Turned off in System Settings. **Open Login Items…** goes there. |
| This build can't be a login item. | A build macOS won't register, such as one built from source. In version 0.7.0 the released app said this by mistake: update to 0.7.1 or later. |

Finder keeps its own background item for vaults in Finder, whatever these switches say. See
[Vaults in Finder](/finder#with-the-app-closed).

## What it does not do

There are no widgets, Focus filters, Shortcuts actions or command palette. Desktop watches only the nodes this Mac
is paired with, and only while it runs.
