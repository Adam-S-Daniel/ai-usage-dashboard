# The usage feed port

A usage feed is one JSON block, `usage_feed`, that a publisher writes at the top level of a JSON file (a "summary")
to say what model use that file stands for. AI Usage's collector reads the block and files the use in its weekly
meter series. This page is the whole contract: a publisher that has never seen AI Usage can write a block from it,
and a reader can be written from it. It defines version 1.

The words used here are neutral on purpose. A **group** is one piece of work (a file belongs to one group). A
**record** is one named part of a group's use: its calls, when they ran and what they used. A **tag** is a short
label the page can slice by, with no meaning known to the reader. The **publisher** writes the block, the
**reader** files it.

Files that go with this page:

- [`usage-feed.schema.json`](usage-feed.schema.json): JSON Schema (draft 2020-12) for a summary file. It holds the
  keys, types and per-item caps. It does not constrain the file's other top-level keys.
- [`tests/fixtures/ports/usage-feed/`](../../tests/fixtures/ports/usage-feed/): valid and invalid summaries, and for
  each one the rows and hourly points a reader must file. Every implementation, on either side of the port, is tested
  against them.
- [`tools/feed-fixture-rows.py`](../../tools/feed-fixture-rows.py): derives the expected numbers from the usage
  estimator package. They are never counted by hand.

## The block

```json
"usage_feed": {
  "v": 1,
  "group": "20261208T120000Z-ab12cd",
  "session": "cse_01ExampleSessionAA",
  "billing": "subscription",
  "tags": {"subject": "example-skill", "arm": "with", "trial": "3"},
  "publisher": {"table": "2026-11-20", "token_points": 0.0312},
  "records": [
    {"id": "agent", "calls": 3, "tags": {"role": "agent", "effort": "high"},
     "spans": [["2026-12-08T12:00:00Z", "2026-12-08T12:03:10Z"]],
     "usage": [{"model": "claude-opus-5-5", "cost_usd": 0.42,
                "tokens": {"input": 1200, "output": 3400, "cache_read": 250000,
                           "cache_write_5m": 12000, "cache_write_1h": 0, "cache_write": 0}}],
     "cost_usd": 0.42}
  ],
  "readings": [{"at": "2026-12-08T12:03:11Z", "meter": "seven_day", "reader": "cli", "percent": 63}]
}
```

| Key | Required | Meaning |
| --- | --- | --- |
| `v` | yes | The version, the number `1`. |
| `group` | yes | Names the piece of work the file belongs to: `^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$`. It plays the part a run's id plays in the reader's identity rules (below). |
| `session` | no | A cloud session's id (`^cse_[A-Za-z0-9]{8,80}$`) when the work ran inside one. A file without it is a piece of work of its own, keyed by `group`. |
| `billing` | no | How the use was paid for. Only `subscription` counts toward the plan. |
| `tags` | no | Labels for the whole group (see Tags). |
| `publisher` | no | `table` (the id of the weight table the publisher priced with) and `token_points` (below). |
| `records` | yes | Up to 8 records. |
| `readings` | no | Readings of the plan's meter taken by a second reader, for checking only. |

A record:

| Key | Required | Meaning |
| --- | --- | --- |
| `id` | yes | The record's name, `^[a-z][a-z0-9_-]{0,23}$`. Used once per block. |
| `calls` | yes | A whole number from 0 to 100000: the calls the page shows for the record. |
| `tags` | no | Labels for this record; they add to the group's. |
| `spans` | yes | 1 to 64 pairs `[start, end]` of UTC times, one per stretch of calls. |
| `usage` | no | 1 to 8 entries, one per model: `model` (`^[A-Za-z0-9][A-Za-z0-9._\[\]-]{0,79}$`), `tokens` (below) and an optional `cost_usd`. |
| `cost_usd` | no | What the whole record cost, in list-price dollars. |

`tokens` names counts by type, each a whole number from 0 to 1,000,000,000,000, absent meaning 0. The types are the
estimator's (`usage_weights/records.py`, `TOKEN_TYPES` and `cache_write`): `input`, `output`, `cache_read`,
`cache_write_5m`, `cache_write_1h` and `cache_write`. `cache_write` is a cache write whose lifetime is unknown. A
publisher that knows the split gives the two kinds; one that does not gives `cache_write`. It never guesses a split
for a reader. `cost_usd` is a number from 0 to 10000, in dollars at list prices. A time is UTC with a `Z`, to the
second or to the millisecond (`2026-12-08T12:03:10Z`, `2026-12-08T12:03:10.250Z`). A `readings` item is `at` (a
time), `meter` and `reader` (each `^[a-z][a-z0-9_]{0,23}$`) and `percent` (a number from 0 to 100).

## Versioning

A file is a **feed file** when it has a top-level `usage_feed` object whose `v` is the number `1`. A reader ignores
a file whose `usage_feed` has any other `v` (or none), exactly as it ignores a file with no `usage_feed`: it counts
nothing from it, reports no error for it and does not guess. The set of keys is closed in a version: a key this page
does not define makes the block not a feed block. Any change a reader of version 1 would misread (a new key, a
changed meaning, a changed cap) is the next version number, published as its own page and schema. A reader may
support several versions at once.

## Caps and checks beyond the schema

A block over any cap is **not a feed block**. The reader counts nothing from its file, as above.

| Cap | Limit |
| --- | --- |
| Records in a block | 8 |
| `usage` entries in a record | 8 |
| Spans in a record | 64 |
| Tags at one level (block, or one record) | 8 |
| Tag key | `^[a-z][a-z0-9_]{0,23}$` |
| Tag value | a string of at most 96 characters on one line (no control character or line separator) |
| The block | 16 KB, that is 16384 bytes of UTF-8, measured on the block written as compact JSON (no whitespace outside strings, no escapes JSON does not require) |

The schema enforces every row of that table except the last. Also a block is not a feed block when any of these
holds, which a schema cannot state:

1. **size**: it is over 16384 bytes as described above;
2. **span-order**: a span's end is before its start;
3. **model-twice**: a record names one model twice, where a model's name is its `model` with a trailing bracketed
   suffix (`[1m]`) and then a trailing eight-digit date suffix (`-20261101`) removed;
4. **record-id-twice**: two records have one `id`;
5. **time**: a time is not a real date and time.

Fixtures `limit-*` hold a block at a time that passes the schema and breaks one rule here, and `valid-at-size-cap`
holds one exactly at the size cap.

## Rules for a reader

These are normative. "Must" means a reader that does otherwise is wrong, and the fixtures say what each rule
produces. The reader's own settings are its **weight table** (a dated table of weights for the plan's meter, such as
the usage estimator's), its **`usd_per_point`** (the dollars of list-price use that one point of the meter is taken
to be) and its model-name rules. The fixtures state the table and rate they use.

**R1. Feed files.** A file is a feed file as in Versioning. The reader takes nothing from the file but the block:
no other top-level key, however it is named, is read. A block that is not a feed block (caps, checks, wrong types,
unknown keys) makes the file not a feed file.

**R2. What counts.** Only a block whose `billing` is the string `subscription` counts toward the plan. Any other
value, or none, is not counted and not guessed: the reader files nothing, compares nothing and reads no readings.

**R3. Identity.** `group` plays the part a run's id plays in the reader's identity rules: a file is known by its
group and its text, the same file counts once wherever it sits, and a file written again with a changed block is a
later version at the same place. Those rules belong to the reader and do not change with this port. `session`, when
given, names the session the use is filed under, and means what a session id means in the reader's transcript data.
A file without it is a piece of work of its own, keyed and titled by `group`.

**R4. Tokens and cache writes.** A record's token types are the estimator's. The reader applies no split rule of
its own to cache writes. `cache_write` counts are priced by the estimator's rule for an unsplit write: at the
model's 5-minute weight (the estimator's point weight; its range runs from the lower of the two kinds' low
weights to the higher of their high weights). A row therefore holds five token counts, and a `cache_write` count is
added to that row's `cache_write_5m`, which prices it the same way.

**R5. Pricing.** Each `usage` entry is priced on its own:

1. If the reader's weight table knows the entry's model, the entry is priced from its `tokens` at the table's
   weights for the plan's all-models meter, in points: `tokens / 1,000,000 * weight` for each type, summed. The
   estimator's model resolution decides whether the table knows a model: an exact match, else the longest table key the
   model starts with, case-insensitively. A guess by family does not count as knowing. An entry whose model is known
   is priced from its tokens even when it also has a `cost_usd`; with no tokens it is priced at zero.
2. Otherwise, when the entry has a `cost_usd` above 0, it is priced from that: points are the dollars over the
   reader's own `usd_per_point`. Its tokens are filed on its row all the same.
3. Otherwise the entry is **unpriced**: its tokens and calls are filed, with no points.

A record with no `usage` is priced from the record's `cost_usd` in the same way (its row stands under the empty
model name), and is unpriced when it has none above 0. A record with `usage` is never priced from its own
`cost_usd`: that figure is for readers who want to compare. An unpriced row is shown as unpriced, never as zero, and
adds nothing to an hour's points. An entry with no tokens and no `cost_usd` above 0 files nothing, and a record
whose entries all file nothing files nothing.

**R6. Sharing among spans.** A record's use is shared among its spans by duration, and each share is filed at its
span's end. A span's weight is its length in milliseconds, at least 1. Whole numbers (token counts and calls) are
shared so that they add up to the total: the cumulative share after span i is the floor of `total * (weights up to
and including i) / (all weights)` in exact integer arithmetic, each span taking the difference from the one before,
the last taking the rest. Dollars are shared by the same weights in floating point (`cost * weight / total weight`).
Spans are taken in the order they are written.

**R7. Calls.** `calls` is the count the page shows. A record with 0 calls counts as having as many calls as spans.
The calls of a record with models are filed under them: the model with the most tokens (ties go to the model whose
name sorts first) takes the record's calls less one for each other model, and at least 1; each other model takes 1.
Only entries that file something take part. Each model's calls are shared among the spans as in R6.

**R8. Rows.** The reader files a row per record, 5-minute bucket and model name, where the bucket is the span's end
in UTC, to the whole second, rounded down to a multiple of 300 seconds. Shares that fall in the same bucket for the
same record and model are added into one row. A row holds: the record's `id`, the bucket, the model name (the
entry's `model` with a trailing bracketed suffix and then a trailing eight-digit date suffix removed; the empty
string for a record priced as a whole), the five token counts, the effort, the merged tags, the calls, and the
dollars or points it was priced at. A share with no calls, no tokens and no dollars files no row.

**R9. Hourly points.** A row's points are the price of its entry or record as in R5 (an unpriced row has none). The
points of an hour (UTC) are the sum of its rows' points, kept at full precision; it is displayed only at the
end. The fixtures give the hour's points from tokens, from dollars and the calls of unpriced rows apart. Two
implementations agree when each hour's points differ by at most one part in 10^9.

**R10. Tags and effort.** `tags` are slices the page offers by key name, with no knowledge of their meaning. A row's
tags are the group's tags with the record's added on top (the record's value wins for a key both give). A row's
**effort** is its `effort` tag when that matches `^[a-z]{1,12}$` and is not `advisor` (the reader's own mark for
another kind of call), and is otherwise empty.

**R11. The publisher's own figure.** `publisher.token_points` is the publisher's own sum of points for the block's
`usage` entries, unscaled, over the all-models meter at its own table `publisher.table`, taken over the entries that
table prices. It is never displayed. When the block counts (R2), its `publisher.table` equals the id of the reader's
weight table, and the reader's table knows the model of every `usage` entry in the block (R5.1, so no entry is priced
by R5.2 or R5.3), the reader compares its own sum of every entry's points, taken whole and not shared, with
`token_points`. The file counts as **mismatched** when the two differ by more than 0.1% of the larger. Otherwise,
and when there is no `publisher`, the file is **not compared**. This checks the port at no cost on every run.
Neither outcome changes what the reader files.

**R12. Readings.** `readings` are optional readings of the same meter by a second reader. A reader uses them only to
check its own readings. They never enter the series the page draws or the logic that finds resets: one reader
rounds down and another to nearest, so a mixed series would show false falls. A reading with `reader` equal to `cli`
is a whole percent rounded down, so its true value lies in `[percent, percent + 1)`.

## What a publisher must make true

- The block follows the schema, the caps and the checks beyond it. A publisher drops a block it cannot make valid
  rather than write a damaged one: a file without a block is still a good file.
- The block is written wherever the file's token counts are written, so it is never out of step with them.
- A record's `usage` is the use its `spans` stand for; the sum of each type over the entries is what the
  publisher itself measured. A publisher that cannot tell the cache-write kinds apart writes `cache_write`.
- `publisher.table` and `publisher.token_points` are optional, but without them the reader's check (R11) has
  nothing to compare.
- No block carries a name, address or identifier of a person: a group's id, a session id, tags and models are all
  the block holds.

## Fixtures

Each fixture is `<name>.summary.json`, a minimal file with a top-level `usage_feed` and some unrelated top-level keys
(one of them, `billing`, is a decoy a reader must not read), and `<name>.expected.json`.

- `valid-*`: the schema accepts the file and the block is a feed block. Its expected file gives `counted`, the
  `rows` (record, bucket, model, five token counts, effort, merged tags, calls, `basis` of `tokens`, `dollars` or
  `none`, the dollars and the points), the `hourly` points per UTC hour and the publisher `compare` result, at the
  stated `table` and `usd_per_point`.
- `invalid-*`: the schema refuses it; the expected file says where (`fails_at`) and why. The block is not a feed block.
- `limit-*`: the schema accepts it and a check beyond the schema refuses it (`rule`). The block is not a feed block.

How they were made, and how to make them again, is in the fixtures' [README](../../tests/fixtures/ports/usage-feed/README.md).
