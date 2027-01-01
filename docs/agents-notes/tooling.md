# Tests, action pins and three.js

Most of this was moved word for word from [`AGENTS.md`](../../AGENTS.md) (decision 7 on Adam-S-Daniel/_agent-guidance#761), which keeps each rule and a pointer here. Relative links are adjusted to this folder. Later additions were written here.

## PowerShell is required by the tests

Some `tests/*.test.mjs` run the collector's PowerShell modules. A missing `pwsh` fails them; it is never a skip, because `pwsh` can be installed anywhere. `tests/pwsh.mjs` finds it (`PATH`, then `/snap/bin` and the other usual places, which a non-login shell lacks) and, on Linux, runs `tools/ensure-pwsh.sh` to install it under `~/.local/powershell` when absent (`PWSH_VERSION` overrides the pinned release). In a fresh container or cloud session just run `node --test tests/*.test.mjs`; if the install cannot run, run the script by hand. Never reintroduce `t.skip` for a missing `pwsh`, and report any non-zero "skipped" count as a problem.

The PowerShell suite, `pwsh -NoProfile -File collector/tests/Run-Tests.ps1`, also needs Pester, which the node tests do not. PSGallery is blocked in a cloud container: download the nuget.org package of the version [`ci.yml`](../../.github/workflows/ci.yml) pins (5.9.1) and copy the contents of its `tools/` folder, not the package root, into `~/.local/share/powershell/Modules/Pester/5.9.1/`, so that `Pester.psd1` is directly in that folder.

## Action pins

Workflows name actions by release tag; [`.github/workflows/actions.lock`](../../.github/workflows/actions.lock) locks each tag to an exact commit, and the runner runs the locked commit even when it disagrees with the tag (incident: [`docs/evidence/2026-11-action-pin-incidents.md`](../evidence/2026-11-action-pin-incidents.md)). The runner rejects forged pins, and GitHub's Require lockfile policy is on; the `pester` job's "Verify action lockfile" step adds early feedback and also flags a lockfile commit that is not what its tag points at now. That step is the shared action [`Adam-S-Daniel/verify-actions-lock`](https://github.com/Adam-S-Daniel/verify-actions-lock), which runs only when a pull request touches workflow dependencies (`.github/workflows/**`, `.github/actions/**`, or an `action.yml`/`action.yaml`), and otherwise skips with a notice. It fails on any `gh actions-lock --verify` finding except `cooldown-config-ignored`, printing each finding's category. Write the exact tag by hand, then regenerate the lockfile with `gh actions-lock --no-narrow` (it keeps the tag as written) and commit both files; review an `actions.lock` diff as you would a SHA pin. A local action must be written `$/<path>`, not `./<path>`: `--verify` rejects `./` as `local-action`, and the default run rewrites it.

- **A lockfile that disagrees with its tags** fails that step as `unreachable-pin` (the tool says "Pinned commit not in upstream history" even when the commit is merely not the tag's). If upstream really moved, `gh actions-lock --accept-moved` re-resolves only the flagged pins to the tag's current commit; tested 2026-10-20, it fixes both a mismatched and an unreachable pin, while `--relock` alone leaves an unreachable pin failing and advances every moved ref. Review the diff before committing.
- **A GitHub API failure fails the step too** as `reachability-unknown`: `--verify` itself exits 0 then, so the action treats any finding (bar `cooldown-config-ignored`) as a failure. Re-run once the API is back.
- **A cross-repo reusable workflow (`jobs.<id>.uses`) is not locked**: it gets no lockfile entry and runs the ref's live commit (tested 2026-10-20), so pin one by full SHA. `--verify` and `sha_pinning_required` both accept a tag or branch there; the Pester test "pins every cross-repo reusable workflow to a full commit SHA" is the check. A same-repo `./.github/workflows/<x>.yml` stays `./`: the tool locks the called workflow's own actions under its entry.

## Vendored three.js

`vendor/three.module.js` and `vendor/three.core.js` are the two build files of the npm package `three`, byte for byte (`.gitattributes` turns off line-ending conversion there). `week.html` imports them only when a third slice is added to its table, and its content security policy allows `'self'` scripts for that alone. Dependabot does not see them. To update: take the newest release at least 7 days old, copy `build/three.module.js`, `build/three.core.js` and `LICENSE` from `npm pack three@<version>`, and change the version and both SHA-256 values in the test "the three.js files are the ones three@... published" in `tests/week.test.mjs`, then look at the model in a browser (`week.html#demo`), since no test draws it.

## Checking motion in Safari's engine

The owner reads the Week page on an iPhone, and Chromium alone has passed shimmer that Safari dropped. After changing anything that draws or moves a group, run `node tools/check-motion.mjs`: it serves this checkout, opens `week.html#demo` in Chromium and WebKit, and fails unless each light of what is in use stands within 2 px of its place on the page and, under "Groups apart", every moving group's Totals bar and chart light run and its swatch, bar and chart light keep one pace. `tools/ensure-webkit.sh` installs WebKit (and, as root, the system libraries it needs) into its own folder first; the script finds it there.

## CI salient paths

The table as it stood, with why some paths are listed. The current list is in [`AGENTS.md`](../../AGENTS.md), "CI salient paths".

| Job | Salient paths |
|---|---|
| `node-test` | `index.html`, `week.html`, `vendor/**` (the tests check its hashes), `tests/**`, `docs/ports/**`, `tools/**` and `collector/timeline-weights.json` (the tools are tested), `collector/AiUsage.psm1` and `collector/Timeline.psm1` (encryption interoperability), `.github/workflows/ci.yml`, `.github/workflows/actions.lock` |
| `pester` | `collector/AiUsage.psm1`, `collector/Timeline.psm1`, `collector/timeline-weights.json`, `collector/tests/**`, `tests/fixtures/**` (the real loop status fixture), `docs/ports/**`, `tools/fill-sealed-evals.ps1` (the tests run it as a script), `tools/ci-salient.sh` (the policy tests read it), `.github/workflows/*`, `.github/actions/*` (lockfile verification covers every workflow and local action) |
