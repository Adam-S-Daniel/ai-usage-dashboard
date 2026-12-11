# Collector run record fixtures

Cases for the run record port, [`docs/ports/collector-run.md`](../../../../docs/ports/collector-run.md), and its JSON
Schema, `schema.json`. Each case is one whole `collector-run.json`. Prefix says what is tested:

- `valid-*`: the schema accepts it.
- `invalid-*`: the schema refuses it.

| Case | What it shows |
| --- | --- |
| `valid-run` | The file: the schema number and the time the run began. |
| `invalid-unknown-version` | `schema` is 2. |
| `invalid-missing-ran-at` | No time. |
| `invalid-time-without-zone`, `invalid-time-as-number` | A time with no `Z`, and a time as a number. |
| `invalid-unknown-key` | A key the version does not have. |

The collector's writer is tested against these files (`collector/tests/AiUsage.Tests.ps1`): what it writes is
accepted by the schema, and every file here is checked against the schema as its name says.
