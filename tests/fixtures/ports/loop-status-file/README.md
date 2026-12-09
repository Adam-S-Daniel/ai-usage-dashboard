# Status file fixtures

Cases for the status file port, [`docs/ports/loop-status-file.md`](../../../../docs/ports/loop-status-file.md), and
its JSON Schema, `schema.json`. Each `*.status.json` is one whole file. `cases.json` gives the reader's clock (`now`),
the defaults, and for each case the file, an optional `max_age_minutes` (the default 20 when absent) and the answer a
reader must give: `ok`, `stale`, `invalid` or `missing` (`absent.status.json` does not exist, as the answer says). The
`too-large` answer is tested with a file made on the spot (a document of 262,144 bytes is accepted, one of 262,145 is
refused), because committing one would put 256 KB of padding in the repository.

Prefix says what is tested:

- `valid-*`: the schema accepts it and a reader answers `ok`.
- `invalid-*`: the schema refuses it and a reader answers `invalid`.
- `limit-*`: the schema accepts it and a check beyond the schema refuses it: `limit-stale` (its `computed_at` is 30
  minutes before `now`) and `limit-future` (30 minutes after).

The collector's reader is tested against these files (`collector/tests/AiUsage.Tests.ps1`).
