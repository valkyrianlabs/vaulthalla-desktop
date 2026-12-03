---
title: AI apps and MCP
navTitle: AI apps
description: Add Vaulthalla Desktop's MCP bridge to Claude Code, Claude and Codex, choose which nodes each app can use, and see what agents can and can never do.
order: 60
status: published
tags:
  - mcp
  - agents
  - claude
  - codex
---

# AI apps and MCP

Vaulthalla Desktop bundles `vaulthalla-mcp`, a stdio MCP server that gives an AI app the tools of every node this
Mac is paired with. On each node the app acts as the Vaulthalla account this Mac was paired by, with that account's
permissions and never more. Destructive commands wait for your approval, and vault keys and secrets are never
reachable by agents.

The AI app starts the bridge itself when it needs it. Vaulthalla doesn't have to be open.

:::toc[On this page]{depth="2" theme="compact"}
:::

## Add an app in one click

Move Vaulthalla to Applications first, so the bridge's path stays valid. Then open **Settings › Agents**. Each app
has a row with its state and one action: **Add**, **Repair** or **Remove**.

| App | How Desktop adds it |
| --- | --- |
| **Claude Code** (the CLI and the Code tab in Claude) | Through `claude mcp`, in your user configuration. |
| **Codex** (the CLI, Codex in ChatGPT and the IDE extension) | Through `codex mcp`, with a 600-second tool timeout written into `~/.codex/config.toml`. |
| **Claude** (the desktop app's chat) | Desktop opens an MCP Bundle with Claude. Click **Install** in Claude's window, then **Check Again** in Vaulthalla. |

**Repair** fixes a registration left behind when the app moved, or one added by hand. Claude's extension is removed
in Claude, under **Settings → Extensions**.

## Add it by hand

**Manual setup** in Settings › Agents has the commands to run yourself:

```bash
claude mcp add --scope user vaulthalla-desktop -- "/Applications/Vaulthalla.app/Contents/Helpers/vaulthalla-mcp" --client claude-code
codex mcp add vaulthalla-desktop -- "/Applications/Vaulthalla.app/Contents/Helpers/vaulthalla-mcp" --client codex
```

or, for Codex, in `~/.codex/config.toml`:

```toml
[mcp_servers.vaulthalla-desktop]
command = "/Applications/Vaulthalla.app/Contents/Helpers/vaulthalla-mcp"
args = ["--client", "codex"]
tool_timeout_sec = 600
```

Without `--client` the bridge serves every paired node with this Mac's pairing, and the per-node switches don't
apply.

## Choose the nodes

Under **Nodes**, every paired node has a switch per app. Nodes are available until you turn them off, including
ones you pair later. A node turned off for an app is hidden from it, and its calls are refused before they reach the
node.

## Pairings and scopes

Desktop can give each AI app its own revocable pairing and scope on a node, with **Give it its own pairing on each
node**. The app is then its own device there, listed by name (for example "Claude Code on Studio"), and can be
revoked alone. It still acts as the same account, with the same permissions: its own pairing separates and names
the app, it never adds anything.

- On nodes running Vaulthalla 1.23 or later its own pairing can also be limited, per app under **Its own pairings
  can do** (see the table below). Narrowing applies at once; widening needs one approval with this Mac's approval key
  (Touch ID, your Apple Watch or your Mac's password; see [Approvals](/devices#approvals-which-prompt-appears-when)).
- Older nodes can't limit it, and Settings › Agents says so on the node's row.
- Giving an app its own pairing needs this Mac's approval key on that node. Where a node can't do it (no approval
  key, an older server, offline), the row shows why, with **Try Again** and **Use This Mac's Pairing**. Without a key,
  choose **Set Up Approvals on This Mac…** on the node's Devices › This Mac first (see
  [Set up approvals on this Mac](/devices#set-up-approvals-on-this-mac)).
- **This Mac's pairing** is never limited. An app that uses it acts with everything the account can do.

| Its own pairings can do | The app can |
| --- | --- |
| **Read only** (the default for a new app) | List and read. The node refuses anything that changes data. |
| **Read and change** | Also create, edit and move. The node refuses destructive commands. |
| **Everything** | Anything the account can, destructive commands included. They still wait for your approval. |

## While Vaulthalla is locked

With **Require an identity check when Vaulthalla opens** on, **Pause AI apps while Vaulthalla is locked** in
Settings › Security stops the bridge while Vaulthalla is locked or not running: every tool, `nodes_list` included,
answers "Vaulthalla Desktop is locked. Unlock it to let AI apps work." and no node is contacted. It is off by default.
It pauses only Vaulthalla's bridge on this Mac. An AI app's own pairing is still a device on your nodes (revoke it
under Devices to stop it), anything running as your macOS user can still read files already in Finder, and the node
is unchanged. See [Identity checks on this Mac](/security#identity-checks-on-this-mac).

These choices are kept in `agent-access.json` and `app-lock.json` beside Vaulthalla's settings: they are convenience
settings, not a boundary against other software running as your macOS user.

## Keeping agents out of a vault

The barrier for agents is the node's own identity check on a vault or on the whole node (it needs the next Vaulthalla
release on the node; see [Identity checks on your nodes](/security#identity-checks-on-your-nodes)). A protected vault
refuses every agent, whichever way it connects: this bridge, an AI app's own pairing, the node's `/mcp` or `vh mcp`.
The node answers that a person must verify, records it, and never offers the agent a way to verify itself. Your own
check in Vaulthalla doesn't open the vault to agents either. What it doesn't cover: an S3 gateway key or share link on
a vault that allows them, and files Finder already downloaded to a Mac where the agent runs as you.

## Confirmations

A tool never confirms on its own. A call that needs confirmation comes back as `needs_confirmation`, and nothing
happens. The bridge tells the agent to show you the message and to call again with `confirm` only after you approve
that exact action. Destructive commands are refused until the call also carries `confirm.destructive`, which needs
your approval first.

## What agents can and can never do

The tools come from each node's own catalog, so they follow the server's version. The bridge lists `nodes_list` and,
for each reachable node, typed tools such as `vaults_*`, `users_*`, `groups_*`, `roles_vault_*` and `recovery_*`,
plus `vh_help`, `vh_read` (read-only commands) and `vh_run` (other `vh` commands). Each tool takes a `node` argument,
the node's id or name.

Agents can never, through Desktop:

- export or import vault keys or secrets, or update secrets;
- set up or tear down a server;
- move files with `vh fs get` or `vh fs put`;
- link servers, or act on mirrored vaults (`vh mirror …` is refused);
- acknowledge, silence or turn back on health findings;
- pair or approve devices (`vh device pair`, `approve` and the like are refused before they reach a node);
- turn remote connections on or off (the node refuses this on agent paths).

See the server's [AI Agents And MCP](https://vaulthalla.io/docs/server/admin/mcp-and-agents) for the node side.

## Logs and timeouts

- A call may take up to 10 minutes. `VAULTHALLA_MCP_TIMEOUT` in the bridge's environment changes that (seconds,
  `0` for no limit). The node may still finish a call the bridge gave up on.
- Codex stops waiting after its own 60 seconds unless `tool_timeout_sec` is set, which Settings › Agents does for
  you.
- The bridge writes protocol messages to stdout and its log to stderr. The log never includes tool arguments or
  results.
- An offline node loses its tools, and a call to it returns an error that says why. `nodes_list` shows every node,
  whether it is reachable, and which pairing the app uses there.
