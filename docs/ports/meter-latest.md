# The meter reading port

`meter-latest.json` is a small JSON file that says how much of each usage window of an account has been used, as of
one reading. AI Usage's collector writes it into a local folder on every run that has a fresh reading, so that other
programs on the same machine can read the account's meter without calling the account's service themselves. This page
is the whole contract: a reader can be written from it without having seen AI Usage. It defines version 1.

Nothing here is a session, a title, a name or any other identifier of work: numbers and times only. The collector
never pushes this file anywhere.

Files that go with this page:

- [`tests/fixtures/ports/meter-latest/schema.json`](../../tests/fixtures/ports/meter-latest/schema.json): JSON Schema
  (draft 2020-12) for the file. It sits beside the fixtures so that one folder is the whole machine-readable port.
- [`tests/fixtures/ports/meter-latest/`](../../tests/fixtures/ports/meter-latest/): files that must be accepted
  (`valid-*`) and files that must be refused (`invalid-*`).

## Where and when

The folder is set in the collector's `config.json` as `export: {"dir": "<absolute path>"}`; without it nothing is
written. The collector writes the file when a run's reading of the account succeeded, and only then: a run whose
reading failed leaves the previous file alone, so the file grows old and a reader sees that it is stale. That is also
why its age does not say whether the collector is running: the account's service can hold the collector off for hours,
and the collector runs all the while without a reading. [`collector-run.json`](collector-run.md) is written on every run
and answers that. This file is written to a temporary file in the same folder and renamed over the old one, so a reader
sees the old file or the new one and never a part of either. The folder is created when it is missing. A failure to
write is logged by the collector (one line, no data) and never fails its run.

## The file

```json
{"schema": 1, "fetched_at": "2026-12-09T12:00:05Z",
 "windows": [
   {"id": "five_hour", "used_pct": 12.5, "resets_at": "2026-12-09T15:00:00Z"},
   {"id": "seven_day", "used_pct": 76.53125, "resets_at": "2026-12-12T17:00:00Z"}]}
```

- `schema`: the number 1. A reader that finds another number treats the file as not available.
- `fetched_at`: when the account's service gave this reading (not when the file was written), as UTC time to the
  second ending in `Z`.
- `windows`: at most 16, in the order the service lists them. Each has:
  - `id`: lowercase letters, digits and underscores, starting with a letter, at most 64 characters. Two ids that a
    reader may rely on are `five_hour` (the session window) and `seven_day` (the weekly window over all models); a
    weekly window of one model is `seven_day_` and the model's name in the same characters. A reader ignores an id it
    does not know and does not assume an id is present.
  - `used_pct`: the percent of the window used, a number from 0 up, at the full precision the service gave. It can pass
    100.
  - `resets_at`: when the window next resets, as a UTC time ending in `Z`, or `null` when the service gave none.

No other key is allowed in version 1; a change of keys is a new `schema` number. The file is one compact line and a
newline.

## Checks beyond the schema

- A reader decides for itself how old a reading may be before it stops using it, from `fetched_at` and its own clock,
  never from the file's modified time.
- A window id is used once in a file; a reader that finds a repeat uses the first.
- A reader treats a missing, unreadable, invalid or stale file as "not available" and keeps working without it.
