## Desktop

### From a finding to what was behind it

- **See what happened around a finding.** Its details list the restarts, version and configuration changes, other findings and
  failed syncs from an hour before it opened, and mark them under the chart. They are near in time, not necessarily the cause. A
  failed sync opens its run: when it ran, how long, how much it moved and its error.
- **See a vault's sync runs.** Under Sync, a vault with a bucket has a strip with one mark for each run: what went well, what
  failed, stalled or was cancelled. Point at one for a summary, click it for everything, and go back to older ones. Runs are kept
  up to 30 days; a busy server keeps fewer of those that succeeded. One that stopped giving a sign of life says since when.
- **From a finding to the failed operation.** A finding about failed operations lists them, and each leads to its place under
  Activity with its path and error.
- **Trends show their range.** A soft band behind a line goes from the lowest to the highest value, and failed operations are
  bars that say when they happened.

These need a server that sends them (1.46.0). Others show what they always did.
