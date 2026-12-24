## Give a local vault its first bucket

A vault that is only on a server's disk can now move to a bucket at AWS, Cloudflare or Backblaze from Desktop, without
`vh` or the web console. The server needs 1.42.0 or later.

- **Vault Settings › Storage › Add a Bucket…** takes a provider credential, which you can add right there, an empty bucket
  and a storage tier.
- Before anything is sent, Desktop says what is missing, such as a backup of the vault's key, and takes you there. For the
  Glacier archive tiers it says that opening a file whose only copy is in the bucket needs a paid restore that takes
  hours, and how long AWS bills every file at least.
- **Start** asks for your approval on this Mac. The server then uploads, checks every file and switches the vault in one
  step. You can close Vaulthalla meanwhile. Vault Settings and the vault's inspector show the progress, the rate and
  the time left.
- Until the switch you can stop it, and the vault stays as it was. If it fails, you see why and can resume it.
- Afterwards every file is still on the server's disk. You decide what may leave it.
