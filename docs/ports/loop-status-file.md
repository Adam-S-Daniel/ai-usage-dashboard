# The status file port

A status file is a JSON document that a program on the same machine writes, and that AI Usage's collector reads on
every run and hands to its page. It replaces running a command on every run: the collector reads a file that someone
else keeps fresh, so its own run does not wait on that program. This page is the whole contract: a writer can be
written from it without having seen AI Usage, and so can a reader. It defines version 1.

The collector decides whether the file is usable (this page). The page decides what it can draw from the document and
refuses what it cannot; the keys it draws are its own business and are not part of this port.

Files that go with this page:

- [`tests/fixtures/ports/loop-status-file/schema.json`](../../tests/fixtures/ports/loop-status-file/schema.json):
  JSON Schema (draft 2020-12) for what the transport needs. It sits beside the fixtures so that one folder is the whole
  machine-readable port.
- [`tests/fixtures/ports/loop-status-file/`](../../tests/fixtures/ports/loop-status-file/): documents, and
  `cases.json`, which says what a reader must answer for each at a fixed time.

## Setting

In the collector's `config.json`: `loopStatus: {"file": "<absolute path>", "maxAgeMinutes": 20}`. `maxAgeMinutes` is
optional; a missing, zero, negative or non-numeric value means 20. A `loopStatus` that also names a `command` uses the
file and never runs the command. A `file` that is empty or not an absolute path is an error.

## The document

One JSON object, at most 262,144 bytes (256 KB), in UTF-8. The transport reads two keys:

- `schema`: the number 1. Text such as `"1"` is not the number.
- `computed_at`: when the writer made the document, as an ISO 8601 time with `Z` or an offset
  (`2026-12-09T11:55:00Z`). This is the document's own time. A file's modified time is never used, because a copy or a
  restore of an old file would look fresh.

Every other key is the page's. A writer keeps `computed_at` current by writing a new document on its own schedule
(the collector runs every 5 minutes, so a writer about as often is enough), and writes it by temp file and rename in
the same folder, so the reader never sees half a file.

## Checks beyond the schema

The reader answers one of five things for a file, at its own clock `now`:

| Answer | When |
| --- | --- |
| `missing` | There is no file at the path. |
| `too-large` | The file is over 262,144 bytes. The reader stops reading at that size, and does not parse it. |
| `invalid` | The text is not JSON; or not an object; or `schema` is not the number 1; or `computed_at` is missing or not a time as text; or `computed_at` is more than 10 minutes after `now` (a clock that disagrees, or a document that is not real). |
| `stale` | `now` minus `computed_at` is more than `maxAgeMinutes` (equal is still fresh). |
| `ok` | None of the above. The document is handed to the page whole. |

A file the reader could not open or read is also an error (`unreadable`), told apart from `missing` only for the log.
Any answer but `ok` is an error with a fixed phrase and no content of the file. The collector's page then keeps the last
good document it had and says the status could not be refreshed, exactly as it does when the command fails.

`cases.json` holds a `now`, and for each document the answer a reader must give; a reader of this port answers the same.
