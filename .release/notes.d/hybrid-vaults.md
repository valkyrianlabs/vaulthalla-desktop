## Choose what a vault stores in the cloud

A server on 1.44 or later has hybrid vaults: for each file and folder at the top of the vault you choose whether it is stored
on the server's disk too, or in the cloud only.

- The item's menu has **Store on Disk** and **Store in Cloud**, with a check mark at the current one. Before anything is
  stored in the cloud, Desktop says which bucket will have the only copy and what downloading it again costs, and for an
  archive that opening a file takes a restore first.
- A cloud marks what is stored in the cloud. In such a folder, a line above the files says so for all of them.
- **Vault Settings › Server Space** sets how new files and folders at the top are stored, and shows what is still to leave the
  server and why.
- **New Vault** has the strategy **Hybrid**. An existing vault becomes hybrid in the web console or with `vh`.
- **On conflict** has a new choice, **Automatic**. On such servers only vaults whose bucket shows the files under their own
  names have this setting.
- In the list view, files and folders now get their mark at once. Before, some never did.
