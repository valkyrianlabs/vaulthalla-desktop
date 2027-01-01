## Desktop

### A server's audit trail: who did what, when

- **Audit Trail, under each server,** for accounts whose role may view audits. Every entry reads as a sentence: who did what to what, from where, and whether it succeeded, failed or was refused.
- **Filters for person, kind of action, vault, time and outcome** are applied by the server, and older entries load as you scroll. The search field looks through what is loaded, and finds an action by its start, such as `auth.login`, on the server.
- **Select an entry for everything the server recorded about it,** in plain words, with the way to the vault, the person or the health finding it names. Anything that could be a secret is not shown.
- **Verify** has the server check that no entry was changed or removed since it was written, and says when it was checked.
- **Export** saves the trail, or the part from a chosen time, in the same file as the web console's export, which can be checked elsewhere.
- Nothing here changes or deletes an entry. The server records who looks at the trail, too.
