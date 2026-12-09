# Meter reading fixtures

Cases for the meter reading port, [`docs/ports/meter-latest.md`](../../../../docs/ports/meter-latest.md), and its JSON
Schema, `schema.json`. Each case is one whole `meter-latest.json`. Prefix says what is tested:

- `valid-*`: the schema accepts it.
- `invalid-*`: the schema refuses it.

| Case | What it shows |
| --- | --- |
| `valid-two-windows` | The usual file: the session window and the weekly window, a fractional percent kept whole. |
| `valid-extra-window` | A weekly window of one model beside the two usual ones; a window at zero. |
| `valid-no-reset-time` | A window whose service gave no reset time: `resets_at` is `null`. |
| `valid-no-windows` | A reading with no windows. |
| `invalid-unknown-version` | `schema` is 2. |
| `invalid-missing-fetched-at`, `invalid-time-without-zone` | A missing time, and a time with no `Z`. |
| `invalid-percent-as-text`, `invalid-negative-percent` | `used_pct` is text, or below 0. |
| `invalid-window-without-reset-key` | A window with no `resets_at` key (it is `null` when there is none, never absent). |
| `invalid-id-uppercase` | An id outside the id shape. |
| `invalid-unknown-key` | A key the version does not have. |
| `invalid-too-many-windows` | 17 windows. |

The collector's writer is tested against these files (`collector/tests/AiUsage.Tests.ps1`): what it writes is
accepted by the schema, and every file here is checked against the schema as its name says.
