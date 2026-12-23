## Choose what stays on the server's disk

A server newer than 1.40.0 can leave files of an S3 vault in its buckets and off its own disk. Desktop now shows and
changes that. This is about the server's disk, not this Mac's.

- Files marks what is only in the buckets and what is kept on the server. **Info** says what each bucket has of a file.
- **Keep on Server…** and **Free Server Space…** first show what is downloaded and what it costs, or what can go and what
  stays and why. Then the server's job runs with progress and **Stop**. Closing the sheet leaves it running.
- **Vault Settings › Server Space** shows how much of the vault is on the server and sets the most it may take.
- Opening or downloading a file that is only in the buckets says that the server gets it first, asks above 100 MB, and no
  longer times out on a large file. In Finder such files are waited for as well.
- Browsing, thumbnails and moving through the gallery never make the server download a file.

On older servers everything looks as before.
