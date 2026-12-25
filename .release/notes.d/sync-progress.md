## Servers

### Watch a sync, and see how complete each copy is

Each server has a **Sync** page (Vaulthalla 1.44 or later on the server):

- **Running syncs, live**: files and bytes done, speed, every file on its way with its own progress, failures and
  repeated parts as they happen, and when the next round is due. The time left is a range that counts in that the last
  large file goes alone and is slower.
- **Copies**: how much of each vault every provider holds, which files are missing and why, and whether the provider
  confirms it or only the server's records say so.

The sidebar shows how far the running sync is, and the menu bar panel has a line for each.
