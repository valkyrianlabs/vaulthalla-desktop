## Desktop

### Health pages that answer for themselves

- **The mark at the top of a health page is about that page.** Runtime no longer shows a warning that belongs to another part of
  the server. The header stays in place while you scroll.
- **Activity says one thing about failures.** Cancelled and old entries are no longer counted as recent failures.
- **The database has a page of its own**, with its figures, its largest tables and its trends. How PostgreSQL performs is shown and
  never counted as a problem. What does stop the server, such as running out of connections, is still reported.
- **Trends show where nothing was recorded.** A gap in the readings is a gap in the line. Restarts, updates, changed settings and
  failed syncs are marked below each chart and listed under them. Point at one chart to read them all at that time.
- **After restoring a server from an older backup**, its Storage page says what that means for its buckets and opens the question
  in the web console.
- **A vault's details tell more:** the scheduled backup and when the next one is due, files still on older keys, the integrity
  check, sync errors, retries and the queue, free space and the bucket's response time, what is kept and for how long, and syncs
  that a budget blocked.
- The "Live" mark rests while the window isn't in front and in Low Power Mode.
