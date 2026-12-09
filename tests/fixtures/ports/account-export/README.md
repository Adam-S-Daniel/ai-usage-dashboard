# Account export fixtures

Cases for the hourly points file, [`docs/ports/account-export.md`](../../../../docs/ports/account-export.md), and its
JSON Schema, `schema.json`. Each case is one whole `usage-hourly.json`. Prefix says what is tested:

- `valid-*`: the schema accepts it.
- `invalid-*`: the schema refuses it.

| Case | What it shows |
| --- | --- |
| `valid-one-feed` | The usual file: one table, three hours logged, one named source with two of them. |
| `valid-two-feeds` | Two named sources; `mismatched` above 0. |
| `valid-two-tables` | A second table that prices from a later time. |
| `valid-no-feeds` | No source has a name. |
| `valid-nothing-logged-yet` | `complete` false, no hours, a source that has read nothing. |
| `invalid-unknown-version` | `schema` is 2. |
| `invalid-missing-tables`, `invalid-no-table`, `invalid-missing-complete` | A missing key, and an empty list of tables. |
| `invalid-unknown-key` | A key the version does not have (here a list of sessions). |
| `invalid-time-without-zone` | A time with no `Z`. |
| `invalid-hour-not-on-the-hour`, `invalid-hour-as-epoch` | A key of `logged` that is not the start of a UTC hour as text. |
| `invalid-negative-points`, `invalid-points-as-text` | Points below 0, and points as text. |
| `invalid-feed-name-uppercase`, `invalid-feed-name-with-session-id` | A source name outside the slug shape; a session id cannot be a name. |
| `invalid-feed-without-sealed-weeks`, `invalid-feed-unknown-key` | A feed with a key missing, and one with a key it does not have. |
| `invalid-feed-count-fractional` | A count that is not a whole number. |
| `invalid-readings-missing-key` | `readings` without `disagree`. |
| `invalid-too-many-feeds` | Nine sources (the collector reads eight). |

The pair `open-weeks.timeline.json` and `open-weeks.usage-hourly.json` is one run of the collector: the timeline
document it makes (the file the Week page reads, here unencrypted) and the export it wrote beside it, in the case
that has these sources:

- `public-results`: four runs, one of them with a judge call priced from its dollars (`r-c`).
- `other-results`: one run (`r-g`).
- a source with no name: a run of its own (`r-e`) and a copy of `r-b`, which `public-results` read first.
- transcripts of the machine's own, one of them in the same hour as a run of `public-results`.
- two cloud routine runs from the account's ledger: one of $1.85 from 05:40 to 06:40 UTC on October 2 (so it is split over two hours), one with no cost recorded.

`collector/tests/Timeline.Tests.ps1` ("usage-hourly.json") makes the pair again and requires both files to be what it
makes; to write them anew after a change of the collector, run that file with `AIU_WRITE_PORT_FIXTURES=1`, read the
diff, and commit it. `tests/account-export.test.mjs` checks every file here against the schema as its name says, and
checks the pair against the sums the page promises (the hours add up to the document's rows; a week of a source adds up
to the same week's `eval_runs` block of `tools/explain-inferred.mjs`).
