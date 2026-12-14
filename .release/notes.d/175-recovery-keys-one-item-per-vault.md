## Recovery Keys: one 1Password item per vault

A vault that one of your servers mirrors to another now has one 1Password item, the original server's, instead of one
per server. Backing up the mirror adds that server's own key checks and attestations to the same item, and the mirror
can restore from it even when the original server is gone. Each server keeps its own row, key-backup grant and record
of the backup. Desktop combines copies only when both servers confirm they are a vault and its mirror, every key of
the mirror came from the original, and a super admin's sign-in on both shows it; otherwise each copy keeps its own item
and the row says why.

Only the original server's own backups add keys to that item. When a mirror holds a key the item doesn't have yet (the
original hasn't backed up since, or the mirror backs up first), the mirror's backup goes to an item of its own as
before, and is recorded in the vault's item once the original has backed that key up too. Desktop backs up the
original before its mirrors in the same run, so usually there is just the one item.

Items made earlier for a mirror on its own are recorded in the vault's item once it holds every key they hold, after
the helper checks that both hold the same keys. They are never changed or removed: the inspector says when one is
covered so you can archive it in 1Password yourself, or that it is a separate older backup to keep.

With vaults kept by this Mac turned on, Recovery Keys also lists them under This Mac, with how each is covered by your
account recovery key.
