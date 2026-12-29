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

- [`tests/fixtures/ports/usage-feed/schema.json`](../../tests/fixtures/ports/usage-feed/schema.json): JSON Schema
  (draft 2020-12) for a summary file. It holds the keys, types and per-item caps, and does not constrain the file's
  other top-level keys. It sits beside the fixtures so that one folder is the whole machine-readable port.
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
  "tags": {"subject": "skill", "target": "example-skill", "arm": "with", "effort": "high"},
  "publisher": {"table": "2026-11-20", "token_points": 0.0312},
  "records": [
    {"id": "agent", "calls": 3,
     "spans": [["2026-12-08T12:00:00.000Z", "2026-12-08T12:03:10.250Z"]],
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
| `location` | no | `cloud` or `local`: where the work ran, for a group that names no `session`. Ignored when `session` is given (R3). |
| `tags` | no | Labels for the whole group. The four a reader keeps are `subject`, `target`, `arm` and `effort` (R10); any other key is allowed by the schema and ignored. |
| `publisher` | no | `table` (the id of the weight table the publisher priced with) and `token_points` (below). |
| `records` | yes | Up to 8 records. |
| `readings` | no | Readings of the plan's meter taken by a second reader, for checking only. |

A record:

| Key | Required | Meaning |
| --- | --- | --- |
| `id` | yes | The record's name, `^[a-z][a-z0-9_-]{0,23}$`. Used once per block. |
| `calls` | yes | A whole number from 0 to 100000: the calls the page shows for the record. |
| `tags` | no | Labels for this record. A publisher writes none in version 1; a reader that finds them lets a record's `subject`, `target`, `arm` or `effort` win over the group's for that record, and ignores every other key (R10). |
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
nothing from it, reports no error for it and does not guess. The set of keys of the block, of a record, of an entry and of `tokens` is closed in a version: a key
this page does not define there makes the block not a feed block. Tags are the one open set: a tag key a reader does
not keep is ignored, never an error, so a publisher can add one without a new version. Any change a reader of version 1 would misread (a new key, a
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

**R3. Identity and place.** `group` plays the part a run's id plays in the reader's identity rules: a file is known
by its group and its text, the same file counts once wherever it sits, and a file written again with a changed block
is a later version at the same place. Those rules belong to the reader and do not change with this port. What a
piece of work is known by on the page, its **entry**, is its group, the record's `id` and the entry fields of R10
(`subject`, `target`, `arm`); no ignored tag is part of it, of a row, or of anything else the reader files. `session`,
when given, names the session the use is filed under, and means what a session id means in the reader's transcript
data. A file without it is a piece of work of its own, keyed and titled by `group`, and its `location` says where it
ran: `cloud` places it in the cloud when the source it was read from names no place of its own, and `local` (or no
`location`) leaves it without one. A `location` is ignored when `session` is given: the session's own place stands.

**R4. Tokens and cache writes.** A record's token types are the estimator's. The reader applies no split rule of
its own to cache writes. `cache_write` counts are priced by the estimator's rule for an unsplit write: at the
model's 5-minute weight (the estimator's point weight; its range runs from the lower of the two kinds' low
weights to the higher of their high weights). A row therefore holds five token counts, and a `cache_write` count is
added to that row's `cache_write_5m`, which prices it the same way.

**R5. Pricing.** Each `usage` entry is priced on its own:

1. **From tokens, when the reader's weight table has the model's own weights.** A reader with dated tables takes the one
   in force at the time a share is filed at, or, for a model that one lacks, the earliest later table that has it. The
   estimator's model resolution
   decides: an exact match, else the longest table key the model starts with, case-insensitively (so a date or bracket
   suffix still resolves). **A guess by family does not count as having the weights**, and a reader that guesses for
   its transcripts must not for a feed entry. The price is in points on the all-models meter: `tokens / 1,000,000 *
   weight` for each type, summed. An entry whose model is known is priced from its tokens even when it also has a
   `cost_usd`, and at zero when it has no tokens.
2. **Otherwise from the entry's dollars**, when its `cost_usd` is above 0: its points are the dollars over the reader's
   own `usd_per_point`. Its tokens are filed on its row all the same. The row is marked as priced from dollars (the
   reader keeps the dollars on it and counts all of its points as resting on assumed weights), so a page shows it as an
   estimate from dollars, never as measured from tokens.
3. **Otherwise the entry is unpriced**: its tokens and calls are filed with no points, and it is never shown as measured
   or as zero. (A model the table lacks, with tokens and no cost, ends here: a reader that guessed by family for
   it would price it, and a feed reader does not.)

A record with no `usage` is priced from the record's `cost_usd` in the same way (rule 2, its row under the empty
model name), and only when it has calls (a `calls` above 0) and a `cost_usd` above 0; otherwise the reader files
nothing for it. A record with `usage` is never priced from its own `cost_usd`: that figure is for readers who want to
compare. An entry with no tokens and no `cost_usd` above 0 files nothing, and a record whose entries all file nothing
files nothing. An unpriced row adds nothing to an hour's points.

**R6. Sharing among spans.** A record's use is shared among its spans by duration, and each share is filed at its
span's end. A span's weight is its length in milliseconds, at least 1. Whole numbers (token counts and calls) are
shared so that they add up to the total: the cumulative share after span i is the floor of `total * (weights up to
and including i) / (all weights)` in exact integer arithmetic, each span taking the difference from the one before,
the last taking the rest. Dollars are shared by the same weights in floating point (`cost * weight / total weight`).
Spans are taken in the order they are written.

**R7. Calls.** `calls` is the count the page shows. A publisher writes the role's turns there, else its calls, else
its number of spans; a reader takes a record's 0 to mean as many calls as spans. The calls of a record with models
are filed under them: the model with the most tokens in all (ties go to the model whose name comes first in ordinal
order) takes the record's calls less one for each other model, and at least 1; each other model takes 1. Only entries
that file something take part (R5). Each model's calls are shared among the spans as in R6.

**R8. Rows.** The reader files a row per record, 5-minute bucket and model name, where the bucket is the span's end
in UTC, to the whole second, rounded down to a multiple of 300 seconds. Shares that fall in the same bucket for the
same record and model are added into one row. A row holds: the record's `id`, the bucket, the model name (the
entry's `model` with a trailing bracketed suffix and then a trailing eight-digit date suffix removed; the empty
string for a record priced as a whole), the five token counts, the entry fields and effort (R10), the calls, and
the dollars or points it was priced at, with whether it rests wholly on assumed weights (R5.2). A share with no calls, no tokens and no dollars files no row.

**R9. Hourly points.** A row's points are the price of its entry or record as in R5 (an unpriced row has none). The
points of an hour (UTC) are the sum of its rows' points, kept at full precision; it is displayed only at the
end. The fixtures give the hour's points from tokens, from dollars and the calls of unpriced rows apart. Two
implementations agree when each hour's points differ by at most one part in 10^9.

**R10. Tags.** A reader keeps four tags and ignores every other key, in the group's `tags` and in a record's. The four
are kept as the entry's fields of the same names (`subject`, `target`, `arm`) and the row's effort (`effort`), each only
in the shape the reader takes today, and are empty otherwise:

- `subject` is `skill` or `guidance`, and is kept only together with a `target`; `target` matches
  `^[A-Za-z0-9][A-Za-z0-9._:-]{0,79}$`. When either is missing or out of shape, both are empty.
- `arm` matches `^[A-Za-z0-9][A-Za-z0-9._-]{0,47}$`.
- `effort` matches `^[a-z]{1,12}$` and is not `advisor` (the reader's own mark for another kind of call).

A record's tag, where a record has one of the four, wins over the group's for that record's rows. An ignored tag is
filed nowhere and is no part of what an entry or a row is known by, so a block with extra tags files exactly the
rows it files without them. A group's tags are labels the page may later offer by key name; adding one a reader does
not keep needs no new version.

**R11. The publisher's own figure.** `publisher.token_points` is the publisher's own sum of points for the block's
`usage` entries, unscaled, over the all-models meter at its own table `publisher.table`, taken over the entries that
table prices. It is never displayed. When the block counts (R2), its `publisher.table` equals the id of the reader's
weight table (with dated tables, the one in force at the block's earliest span start, and no later one), and that
table knows the model of every `usage` entry in the block (R5.1, so no entry is priced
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
- One entry per model: models whose names are equal once a trailing bracketed suffix and then a trailing
  eight-digit date suffix are removed are merged into one entry, tokens and dollars summed (a block that names one
  twice is not a feed block).
- A span ends when a call ended and is as long as the call ran, at least 1 millisecond; a record with no call to
  place gets one span ending when the whole piece of work ended. `calls` is the record's turns, else its calls, else
  its number of spans.
- Group `tags` carry `subject`, `target`, `arm` and `effort` when the publisher knows them, each left out when empty
  or not in the shape R10 gives. A publisher writes no other tag unless a reader is known to use it, and no record
  tags: every tag key is one more thing a reader may offer to slice by.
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
  `rows` (record, bucket, model, five token counts, `subject`, `target`, `arm`, `effort`, calls, `basis` of `tokens`,
  `dollars` or `none`, the dollars, the points and, for `dollars` rows, `assumed` 1), the `place` of a piece of work
  whose source names none, the `hourly` points per UTC hour and the publisher `compare` result, at the
  stated `table` and `usd_per_point`.
- `invalid-*`: the schema refuses it; the expected file says where (`fails_at`) and why. The block is not a feed block.
- `limit-*`: the schema accepts it and a check beyond the schema refuses it (`rule`). The block is not a feed block.

How they were made, and how to make them again, is in the fixtures' [README](../../tests/fixtures/ports/usage-feed/README.md).
