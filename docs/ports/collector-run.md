# The collector run port

`collector-run.json` is a small JSON file that says when AI Usage's collector last ran. The collector writes it into the
same local folder as [`meter-latest.json`](meter-latest.md), on every run, so that other programs on the same machine
can tell whether the collector is running without reading anything the account's service said. This page is the whole
contract: a reader can be written from it without having seen AI Usage. It defines version 1.

It exists because `meter-latest.json` cannot answer that question. That file is written only on a run whose reading of
the account succeeded, and the account's service can hold the collector off for hours at a time (it answers a request
with a wait before the next one). During such a hold the collector still runs every few minutes, and `meter-latest.json`
stands still, so its age says "the collector is not running" when it is. This file is written whether or not a reading
came back.

Nothing here is a session, a title, a name or any other identifier of work: one time. The collector never pushes this
file anywhere.

Files that go with this page:

- [`tests/fixtures/ports/collector-run/schema.json`](../../tests/fixtures/ports/collector-run/schema.json): JSON Schema
  (draft 2020-12) for the file. It sits beside the fixtures so that one folder is the whole machine-readable port.
- [`tests/fixtures/ports/collector-run/`](../../tests/fixtures/ports/collector-run/): files that must be accepted
  (`valid-*`) and files that must be refused (`invalid-*`).

## Where and when

The folder is the one `meter-latest.json` goes to, set in the collector's `config.json` as
`export: {"dir": "<absolute path>"}`; without it nothing is written. The collector writes the file on every run, near
its start, after it has asked the account for its reading and whether or not that reading came back. A run that dies
before that point, or is killed, writes nothing, so the file grows old and a reader sees that. The file is written to a
temporary file in the same folder and renamed over the old one, so a reader sees the old file or the new one and never a
part of either. The folder is created when it is missing. A failure to write is logged by the collector (one line, no
data) and never fails its run.

## The file

```json
{"schema": 1, "ran_at": "2026-12-10T18:05:03Z"}
```

- `schema`: the number 1. A reader that finds another number treats the file as not available.
- `ran_at`: when the collector's run began, as UTC time to the second ending in `Z`.

No other key is allowed in version 1; a change of keys is a new `schema` number. The file is one compact line and a
newline.

## Checks beyond the schema

- A reader decides for itself how old a run may be before it takes the collector to have stopped, from `ran_at` and its
  own clock, never from the file's modified time. A run takes up to three minutes and starts every five, so a reader
  that waits fewer than ten minutes will see a running collector as stopped now and then.
- A reader treats a missing, unreadable, invalid or stale file as "not available", and keeps working without it. A file
  from a collector that does not write this one is missing, which says nothing about whether it is running; a reader
  that must work with such a collector falls back to its own rule for it.
- This file says only that the collector ran. Whether the run got a reading, and how fresh it is, is in
  [`meter-latest.json`](meter-latest.md), by its `fetched_at`.
