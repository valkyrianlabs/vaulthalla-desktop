## Desktop

### A server's health says what is wrong, and why

- **The Overview starts with the answer**: "All is well", or how many things need attention. Below it are the findings, worst
  first, then one row for each check: Runtime, Filesystem, Storage, Database, Operations, Sync and Cost, each with its main
  figure and its last 24 hours.
- **Click a finding to see why.** It opens beside the page with the values behind it and their limit, the last day with the moment it
  opened, what it is about, and what you can do. Servers that don't send reasons yet show what they always did.
- **The Runtime, Filesystem, Storage and Activity pages are shorter.** Each leads with a sentence and the figures that matter.
  Everything else is behind a named row, opened for you when there is a problem in it.
- **A finding that clears says so** and when, before it leaves the list.
- **An unreachable server keeps its last readings**, dimmed, with the time they were read.

### Fixed

- The sidebar's Sync icon no longer disappears when it shows a warning.
- The selected row in the sidebar and in tables uses Vaulthalla's own color with a marker at its edge.
- Settings and inspectors use the panel color instead of the system's gray.
- Warnings and errors written in amber or red now have a symbol too.
