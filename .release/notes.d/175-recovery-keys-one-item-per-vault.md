## Recovery Keys: one 1Password item per vault

A vault that one of your servers mirrors to another now has one 1Password item, the original server's, instead of one
per server. Backing up the mirror adds that server's own key checks and attestations to the same item, and the mirror
can restore from it even when the original server is gone. Each server keeps its own row, key-backup grant and record
of the backup. Desktop combines copies only when both servers confirm they are a vault and its mirror, every key of
the mirror came from the original, and a super admin's sign-in on both shows it; otherwise each copy keeps its own item
and the row says why.

Items made earlier for a mirror on its own are recorded in the vault's item at the next backup, after Desktop checks
that both hold the same keys. They are never changed or removed: the inspector says when one is covered so you can
archive it in 1Password yourself.

With vaults kept by this Mac turned on, Recovery Keys also lists them under This Mac, with how each is covered by your
account recovery key.
