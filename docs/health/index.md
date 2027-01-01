---
title: Server health findings
navTitle: Health findings
description: Where Vaulthalla Desktop shows each node's health findings, what acknowledged and silenced mean, and how to acknowledge, silence, turn back on and act on a finding.
order: 32
status: published
tags:
  - health
  - findings
  - notifications
---

# Server health findings

Each node checks itself and reports **findings**: warnings and errors such as a disk filling up or a sync falling
behind, most severe first. Desktop shows them on the node's Overview, on Home, on All Nodes, in the menu bar panel and
in notifications.

On nodes running Vaulthalla 1.28 or later you can also say two things about a finding:

- **Acknowledge**: "I have seen this." The mark ends by itself when the finding clears or gets worse.
- **Silence**: "Stop telling me about this", for a time or until someone turns it back on. A silence doesn't cover
  the finding getting worse.

The node keeps this state, so every Mac, the web console and `vh health` see the same thing.

:::toc[On this page]{depth="2" theme="compact"}
:::

## Where findings appear

| Place | What it shows |
| --- | --- |
| A node's **Overview** | The node's findings under **Needs attention**, and a **Silenced** list. The **Runtime**, **Filesystem**, **Storage** and **Activity** pages (:kbd[⌥+⌘+2] to :kbd[⌥+⌘+5]) show where each comes from. |
| **Home** | Under **Needs attention**, the errors and warnings of the nodes online now that nobody acknowledged or silenced, with the node's name on each. Its menu has **Acknowledge** and **Silence** too. |
| **All Nodes** | **Needs attention** across every node, most severe first, with the node's name on each. |
| The menu bar panel | **Needs attention** and **Silenced**, across every node. See [Menu bar](/menu-bar#the-panel). |
| Notifications | New errors, and the warnings the node marks as worth telling. See [Notifications](/menu-bar#notifications). |
| The sidebar | A badge on a node's **Overview** while it has findings. |

Click a finding to see what's behind it.

## What was behind a finding

On nodes running Vaulthalla 1.46 or later, a finding's details also show:

- **Around that time**: restarts, version and configuration changes, other findings and failed syncs, from an hour before the
  finding opened until now, or until it cleared. The chart marks each of them. They are near in time, which doesn't make any of
  them the cause. Click a failed sync to see its run. Configuration changes need the permission to view the audit trail.
- **What it is about**: a vault leads to the vault, and a failed operation to its place under **Activity**, with its path and
  error.

A vault with a bucket lists its **sync runs** under **Sync** beside the Vaults page, one mark for each, the newest on the right.
Point at a mark for a summary, click it for everything about the run, and choose **Show Older** for earlier ones. The node keeps
runs up to 30 days, and fewer when it is busy. A run marked **No sign of life** never said that it ended: the node most likely
stopped in the middle of it.

## What a finding's state means

| State | The line under it | Menu bar icon and notifications | You can |
| --- | --- | --- | --- |
| Active | Nothing extra | Counts toward the icon's state and notifies | Acknowledge, Silence |
| Acknowledged | "Acknowledged by *person*, *time*" | Doesn't count and doesn't notify | Silence, Turn Back On |
| Silenced | "Silenced by *person* until *time*" | Doesn't count and doesn't notify until the silence ends | Turn Back On |

A silence covers a kind of finding, whether or not it is active now, so the Silenced list can show a finding marked
"Not active now". Nothing is made to look healthy: the Health pages still show a silenced error as an error.

## Acknowledge or silence a finding

Open the finding's menu (the **…** button beside it) on the Overview, All Nodes or the menu bar panel:

- **Acknowledge** marks the finding you're looking at.
- **Silence** offers **For 1 Hour**, **For 24 Hours**, **For 7 Days** and **Until I Turn It Back On**.
- **Turn Back On** ends an acknowledgement or a silence.

A finding's notification has **Acknowledge** and **Silence for a Day**, which do the same; macOS may ask you to unlock
first. If the node refuses, a follow-up notification says why.

These actions need the server permission to manage health (`admin.stats.manage`, which super admins have). Without
it, the menu offers only the finding's remedies. See the server's
[Users, Groups, And Roles](https://vaulthalla.io/docs/server/admin/users-groups-roles).

## Fix what a finding points at

Many findings name a remedy: a button under the finding (or an item in its menu) that opens the section of
Desktop the node names. Desktop never runs a command for you.

When a finding looks like a defect rather than a setting, choose **File a Report…** from its menu on All Nodes. See
[Report a problem](/troubleshooting#report-a-problem).

## Older nodes

On a node older than 1.28, findings show without states or actions, and Settings › Notifications uses the switch
**A node reports any other warning** for every warning (off by default, since older nodes raise one during every
upload). On one older than 1.46, a finding's details leave out what happened around it, and a vault shows only its latest sync run.

AI apps can read findings but can't acknowledge, silence or turn them back on, on any path.
