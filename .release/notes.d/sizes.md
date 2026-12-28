## Servers

### Sizes mean the same as on the server

Desktop, the web console and `vh` now all count sizes in 1000 and write them the same way: a file that is 677 GB here is 677 GB
there. For the web console and `vh` that starts with the server's next release; until then they still count in 1024.

- **Quotas and limits are set in MB, GB and TB.** They used to be GiB. One you already have keeps its size to the byte: 25 GiB still
  stands there as 25 GiB, with the 26.8 GB that is below it, until you change it.
- **The request guardrails** cap a sync's downloads at 1, 10 and 100 GB when you pick one. A vault with the earlier 1, 10 or
  100 GiB keeps it.
- **The versions a mirror keeps** are limited by a size such as 20 GB. The field used to ask for bytes.
