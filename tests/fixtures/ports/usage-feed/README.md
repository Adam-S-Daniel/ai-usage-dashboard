# Usage feed fixtures

Cases for the usage feed port, [`docs/ports/usage-feed.md`](../../../../docs/ports/usage-feed.md), and its JSON Schema,
`schema.json`. Each case is a
minimal summary file, `<name>.summary.json` (a top-level `usage_feed` plus unrelated keys a reader must ignore), and
the answer, `<name>.expected.json`. Every implementation of the port must reproduce the answers: today only the
schema test reads them (`tests/usage-feed-port.test.mjs`); the collector's reader and the publisher's own checks
are tested against the same files when they exist.

Prefix says what is tested:

- `valid-*`: the schema accepts it and the block is a feed block.
- `invalid-*`: the schema refuses it (`fails_at` is the path of the error, `usage_feed.records[0].spans` style).
- `limit-*`: the schema accepts it and a check beyond the schema refuses it (`rule`: `size`, `span-order`,
  `model-twice`, `record-id-twice`).

| Case | What it shows |
| --- | --- |
| `valid-single-record` | One record, one span, an entry whose model has a bracket suffix; the four group tags (`subject`, `target`, `arm`, `effort`); the publisher's figure matches (`match`). |
| `valid-ignored-tag` | The same block with a `trial` and a `role` tag on the group and on the record: the expected rows, hourly points and comparison equal `valid-single-record`'s (a test holds them equal). |
| `valid-tags-out-of-shape` | A target with a space (so `subject` and `target` are both empty), an effort with a capital: only the arm is kept. |
| `valid-location-cloud`, `valid-location-local`, `valid-location-ignored-with-session`, `valid-no-session` | `location` for a group with no `session`: `cloud` places it in the cloud, `local` or none leaves it unplaced; with a `session`, `location` is ignored and the session's place (cloud) stands. |
| `valid-multi-span-sharing` | Three spans of unequal length across an hour boundary, shared by duration in whole numbers; two spans in one 5-minute bucket become one row; a model with a date suffix; an unsplit `cache_write` added to the 5-minute count; calls shared among two models; a record's `effort` winning over the group's, and an ignored record tag; a record ending exactly on a bucket edge; no `session`; `readings` present and unused for rows. |
| `valid-no-usage-priced-from-cost` | A record with no `usage` is priced from its `cost_usd` over `usd_per_point` (12.35), under the empty model name, marked `assumed` 1; a group effort of `advisor` reads as none. |
| `valid-unknown-model-priced-from-cost` | A model the table does not know is priced from its entry's `cost_usd` while a known model beside it is priced from tokens (its `cost_usd` is ignored); the publisher check is `not_compared` because an entry was not resolved. |
| `valid-unpriced` | An unknown model with tokens and no cost is a row with `basis` `none` and `points` null, never zero (its calls show as `unpriced_calls`). A record with no `usage` and no cost, and one with a cost but no calls, file nothing. |
| `valid-billing-api`, `valid-billing-absent` | `billing` not `subscription`, or missing: counted false, no rows, no comparison. The top-level `billing` decoy says `subscription` in these and `api` elsewhere; neither is read. |
| `valid-publisher-mismatch` | `publisher.token_points` is 1% off, over the 0.1% line: `mismatched`. |
| `valid-publisher-other-table` | The publisher priced at another table id: `not_compared`. |
| `valid-caps-at-limit` | 8 records, 8 entries in a record, 64 spans in a record, 8 tags at the block and a record, a 96-character tag value. |
| `valid-at-size-cap` | The block is exactly 16384 bytes as compact JSON. `limit-over-size-cap` is the same block at 16385. |
| `invalid-*` | One broken key, type or cap each: unknown `v` (the file is not a feed file), a bad `location`, a missing key, an unknown key, 9 records, 9 entries, 65 spans, 9 tags, a bad tag key, a 97-character value, a two-line value, a negative or fractional count, a time with no `Z`. |
| `limit-span-ends-before-start`, `limit-model-named-twice`, `limit-record-id-twice` | The checks beyond the schema. |

## Expected files

A `valid-*` file holds: `counted` (billing is `subscription`), `place` (`cloud` or null: where a piece of work is shown to have run when its source names no place), `table` and `usd_per_point` (the reader's weight
table, `2026-11-20`, and its rate, 12.35 dollars of list-price use per point), `rows`, `hourly` and `compare`.

- A row: `record`, `bucket` (UTC start of the 5-minute bucket), `model` (suffixes removed; `""` for a record priced as
  a whole), `tokens` (the five counts, a `cache_write` already added to `cache_write_5m`), `subject`, `target`, `arm`
  and `effort` (the four kept tags, empty when absent or out of shape), `calls`, `basis` (`tokens`, `dollars` or
  `none`), `usd` (the shared dollars, for `dollars` rows), `assumed` (1 for `dollars` rows) and `points`. Rows are a set keyed by (`record`, `bucket`, `model`); their order does not matter.
- An hour: `points_tokens`, `points_dollars`, `points` (their sum) and `unpriced_calls`. Compare points at one part
  in 10^9 (`1e-9`), not exactly: sums may be added in another order.
- `compare`: `result` (`match`, `mismatched` or `not_compared`), the reader's own sum when compared and the
  publisher's figure.

`invalid-*` and `limit-*` expected files are written by hand: `{"is_feed": false, "reason": ..., "fails_at" or "rule": ...}`.

## Where the numbers come from

Never from a hand count. `tools/feed-fixture-rows.py` applies the port's rules to each `valid-*.summary.json` and
prices with the usage estimator's own `estimate` function:

```
python3 tools/feed-fixture-rows.py --estimator <claude-plan-usage-estimator clone>          # rewrite the expected files
python3 tools/feed-fixture-rows.py --estimator <claude-plan-usage-estimator clone> --check  # fail if any differs
```

The files here were made with the estimator at commit `9b6d7e8594787566a76d284e0e251343a8c0ba6b` (package version
0.1.0, weight table `2026-11-20`; `collector/timeline-weights.json` holds the same weights for its models, and more models). The publisher's `token_points` in the
fixtures that carry one were computed the same way, from the entries the table prices. The script needs only the
Python standard library and that clone; it changes neither the clone nor this repository's other files. The test
(`tests/usage-feed-port.test.mjs`) checks each expected file against its summary (tokens and calls conserved, hourly
points equal to the rows', the publisher check consistent), so a hand edit that breaks them fails.
