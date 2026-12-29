# The account export port: usage-hourly.json

AI Usage's collector writes small JSON files into one local folder so that other programs on the same machine can
read an account's use without calling the account's service, parsing any log, or knowing anyone's calendar.
[`meter-latest.json`](meter-latest.md) says what the plan's meter read, and [`collector-run.json`](collector-run.md) says
when the collector last ran. This page defines the third file,
`usage-hourly.json`: the points the collector's own logs hold for each UTC hour, for the weeks still open. This page
is the whole contract: a reader can be written from it without having seen AI Usage. It defines version 1.

Nothing here is a session, a title, a routine, a repository or any other identifier of work: numbers, times, and the
names of sources that the owner gave them in the collector's own settings. The collector never pushes this file
anywhere.

Files that go with this page:

- [`tests/fixtures/ports/account-export/schema.json`](../../tests/fixtures/ports/account-export/schema.json): JSON
  Schema (draft 2020-12) for the file. It sits beside the fixtures so that one folder is the whole machine-readable
  port.
- [`tests/fixtures/ports/account-export/`](../../tests/fixtures/ports/account-export/): files that must be accepted
  (`valid-*`) and refused (`invalid-*`), and one real pair, `open-weeks.timeline.json` and
  `open-weeks.usage-hourly.json`, from one run of the collector: the second is the export the first yields, so the
  sums below can be checked on them.

## Where and when

The folder is the one `meter-latest.json` goes to, set in the collector's `config.json` as
`export: {"dir": "<absolute path>"}`; without it nothing is written. The collector writes the file at each publish of
its weekly timeline (every 30 minutes by default, `timeline.publishEveryMinutes`), and not on a run that does not
publish, so a reader judges the file's age by `generated_at`, never by the file's modified time. The file is written
to a temporary file in the same folder and renamed over the old one, so a reader sees the old file or the new one and
never a part of either. A failure to write is logged by the collector (one line, the kind of fault and nothing it
read) and never fails its run.

## The file

```json
{"schema": 1, "generated_at": "2026-10-04T12:00:00Z",
 "tables": [{"id": "2026-11-20", "usd_per_point": 12.35, "from": "2026-09-21T00:00:00Z"}],
 "from": "2026-09-21T00:00:00Z", "to": "2026-10-04T12:00:00Z", "complete": true,
 "logged": {"2026-10-03T22:00:00Z": 2.3369543243314173},
 "feeds": {"public-results": {"files": 4, "mismatched": 0, "not_compared": 0, "sealed_weeks": 0,
                              "by_hour": {"2026-10-03T22:00:00Z": 2.1712015727578162}}},
 "readings": {"compared": 0, "disagree": 0}}
```

- `schema`: the number 1. A reader that finds another number treats the file as not available.
- `generated_at`: when the file was made, as UTC time to the second ending in `Z`. Every time in the file has that form.
- `tables`: at least one, in order of `from`. Each is a table of weights that prices the points of the file, with its
  `id`, the dollars of list-price use one point is taken to be (`usd_per_point`), and `from`, the time from which it
  prices. The first one's `from` is the file's own `from`: a file priced with more than one table lists each, and a
  reader that wants the table of an hour takes the last whose `from` is at or before the hour. A later table starts
  where it takes effect, or earlier, at the first hour that holds a call on a model only it has (a table is listed so
  only when it prices every model of the earlier one the same).
- `from` and `to`: the span the file covers. `from` is the Monday 00:00 UTC that the collector's daily files begin
  at, so a week is never half in the file; `to` is the time of the collector's run (equal to `generated_at`). Weeks
  sealed before `from` are not read for this file.
- `complete`: `true` when the collector had read everything it was asked to (every transcript, cloud log and results
  source) when it made the file, else `false`: a reader that needs a whole week treats a week with `complete` false as
  not yet known.
- `logged`: an object from a UTC hour to points. The hour is the start of the hour, `YYYY-MM-DDTHH:00:00Z`. See below
  for what the points hold.
- `feeds`: an object from a source's name to what that source's own files hold (below). A source with no name in the
  collector's settings is not here; its work is in `logged` all the same.
- `readings`: how the collector's check of the plan's meter went: `compared` readings of a second reader against the
  meter, `disagree` of them did not agree (an agreement is a pair of ranges that overlap; see the collector's page on
  the feed it reads).

No other key is allowed in version 1; a change of keys is a new `schema` number. The file is one compact line and a
newline. Hours are in ascending order, and an hour with no points is absent: an absent hour is zero.

## What the points are

A **point** is one percent of the weekly allowance of the plan's meter, at the weights of the table that prices the
hour. They are the collector's own figures, **unscaled**: the Week page scales its logged figures to what the meter
can hold, and a reader of this file does its own scaling or none. A call priced from its dollars (a call whose tokens
were not kept, or on a model the table lacks) counts at its dollars over `usd_per_point`, as the page prices it.

`logged` is what the Week page's own estimate holds, which is what the page's `entries()` and `weekModel()` make of
the timeline document, and each of these is a rule of the file:

1. **Rows at the weights.** Every row the document holds that the table prices, at its points, filed at the start of
   the UTC hour its five-minute bucket falls in. A row the table has no weight for, and no dollars to price from, adds
   nothing.
2. **Without work Claude Duet's credit paid for.** A row the credit paid for never touched the plan meter, so it is
   no part of anything in points; the page leaves it out of its estimate, and so does this file.
3. **With cloud routine runs.** The document lists the routine runs it knows from the account's ledger, and the page
   adds each to its estimate at its cost in dollars over `usd_per_point`, spread evenly over the five-minute buckets the
   run lasted (at most 288, from the bucket its start falls in). So does this file. A run with no cost adds nothing.
   Routine runs are in no feed.
4. **Without inferred use.** What the page puts down to the meter rising beyond the logs ("Cloud, inferred", "one of
   several sessions", traced use) is made from the meter and is no part of the document, so it is not here.

A reader that needs the meter's own rise reads [`meter-latest.json`](meter-latest.md) and its own history; this file
holds what the logs account for.

## Feeds

A feed is a results source the collector reads, named in its settings (`timeline.evalRuns`, each entry's optional
`name`, a slug `^[a-z][a-z0-9-]{0,31}$` that no other entry has; at most 8 entries are read). Each feed in `feeds` has:

- `files`: how many of the source's files carried a usage feed block that counted (the usage feed port,
  [`usage-feed.md`](usage-feed.md)) since the collector began to count by source. A file is counted once, for the
  source that read it first, and again when it is written again with changed content.
- `mismatched`: of those files, how many the collector found a publisher's own figure for that did not agree with its
  own sum (more than 0.1% apart, at one table and with every entry's own weights).
- `not_compared`: how many had no such figure, or one at another table, or an entry the table lacks weights for.
- `sealed_weeks`: how many weeks the collector's one-time fill of sealed weeks has filled with this kind of work. The
  fill reads every source at once, so each feed carries the same count. It is taken from the fill's own record, the
  copies it keeps of each week before it writes the week, and it is 0 where the fill has not run.
- `by_hour`: the points the source's own runs hold, in the same hours and at the same rule as `logged` (so each hour
  of a feed is part of the same hour of `logged`, never more). A run counts once wherever it sits, for the source that
  read it first; a run read by a source with no name is in `logged` only. A run belongs to its source, not to the name
  the source had when the run was read: a source given a name (or a new one) after its runs were read holds all of
  them in every hour the file covers, as soon as the file is next written. A reader can therefore take a feed to be
  complete for every hour of `[from, to]` when `complete` is true.

`files`, `mismatched` and `not_compared` count since the collector began to count by source, and start again when the
collector reads everything again from the start (a rebuild of its state). They say how well the port is working. They
are not points.

## Checks beyond the schema

- Hours in `logged` and in each `by_hour` are in ascending order and lie in `[from, to]`.
- Every hour of a feed's `by_hour` is also an hour of `logged`, and is not above it beyond rounding.
- The hours of `logged` add up to the unscaled points of the rows and routine runs of the timeline document for the
  same span, with the rules above (the fixture pair checks this to a part in a billion).
- A week of a feed's `by_hour`, in the reader's own calendar, adds up to the points of that week's eval runs in the
  same document, where every run belongs to a named source. This holds for every week of the file whenever the sources
  were named: the collector reads the name when it writes the file, never when it read the run.
- A reader decides for itself how old the file may be before it stops using it, from `generated_at` and its own clock.
- A reader treats a missing, unreadable, invalid or stale file as "not available" and keeps working without it.
