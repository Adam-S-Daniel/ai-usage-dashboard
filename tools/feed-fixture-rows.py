#!/usr/bin/env python3
"""Derive the expected rows of the usage feed port's fixtures (docs/ports/usage-feed.md).

    python3 tools/feed-fixture-rows.py --estimator <claude-plan-usage-estimator clone> [--check]

For every tests/fixtures/ports/usage-feed/valid-*.summary.json this applies the port's reader rules to the file's
`usage_feed` block and writes (or with --check, compares against) the sibling `<name>.expected.json`. The token
weights come from the estimator package's own `estimate`, never from a hand count, and the table is the estimator's
`2026-11-20`. The estimator is imported from the clone and never changed. The script calls no network and no model.

It is a second, independent statement of the sharing rule beside the reader in collector/Timeline.psm1; the numbers it
writes are what both implementations must reproduce. The files named `invalid-*` and `limit-*` have hand-written
expected files and are not touched here.
"""
import argparse
import json
import re
import subprocess
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path

TABLE_ID = "2026-11-20"
USD_PER_POINT = 12.35  # collector/timeline-weights.json "usd_per_point"
BUCKET = 300
ROW_TOKENS = ("input", "output", "cache_read", "cache_write_5m", "cache_write_1h")
EFFORT = re.compile(r"^[a-z]{1,12}$")
TARGET = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:-]{0,79}$")
ARM = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,47}$")
KEPT_TAGS = ("subject", "target", "arm", "effort")
EPOCH = datetime(1970, 1, 1, tzinfo=timezone.utc)


def epoch_ms(stamp):
    t = datetime.fromisoformat(stamp.replace("Z", "+00:00"))
    return (t - EPOCH) // timedelta(milliseconds=1)


def iso(sec):
    return datetime.fromtimestamp(sec, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def entry_fields(tags):
    """The four tags a reader keeps, each only in the shape the collector takes; every other key is ignored."""
    out = {"subject": "", "target": "", "arm": "", "effort": ""}
    if tags.get("subject") in ("skill", "guidance") and TARGET.match(tags.get("target", "")):
        out["subject"], out["target"] = tags["subject"], tags["target"]
    if ARM.match(tags.get("arm", "")):
        out["arm"] = tags["arm"]
    effort = tags.get("effort", "")
    out["effort"] = effort if EFFORT.match(effort) and effort != "advisor" else ""
    return out


def split(total, weights):
    """`total` shared by weight in whole numbers that add up to it: cumulative floor, the last part takes the rest."""
    whole, run, given, out = sum(weights), 0, 0, []
    for i, w in enumerate(weights):
        run += w
        upto = total if i == len(weights) - 1 else total * run // whole
        out.append(upto - given)
        given = upto
    return out


def model_name(model):
    """The row's model: a trailing bracketed suffix and a trailing eight-digit date suffix removed."""
    return re.sub(r"-\d{8}$", "", re.sub(r"\[.*\]$", "", model))


def read_estimator(clone):
    sys.path.insert(0, str(clone))
    from usage_weights import estimate, load_table  # noqa: E402
    from usage_weights.records import resolve_model  # noqa: E402
    commit = subprocess.run(["git", "-C", str(clone), "rev-parse", "HEAD"], capture_output=True, text=True, check=False).stdout.strip()
    return estimate, load_table(TABLE_ID), resolve_model, commit


class Pricer:
    def __init__(self, clone):
        self.estimate, self.table, self.resolve, self.commit = read_estimator(clone)
        self.known = {m for meter in self.table["meters"].values() for m in meter["models"]}

    def knows(self, model):
        return self.resolve(model, self.known) is not None

    def points(self, model, tokens):
        """All-models points for `tokens` of `model` at the table's point weights (the estimator's `estimate`)."""
        return self.estimate([{"model": model, "tokens": tokens}], self.table, "all_models", on_unknown="error").points


def apply_rules(block, pricer):
    """The reader rules of docs/ports/usage-feed.md, in order, for one valid block."""
    counted = block.get("billing") == "subscription"
    place = "cloud" if block.get("session") else ("cloud" if block.get("location") == "cloud" else None)
    out = {"is_feed": True, "counted": counted, "group": block["group"], "session": block.get("session"), "place": place,
           "table": TABLE_ID, "usd_per_point": USD_PER_POINT, "rows": [], "hourly": [], "compare": None}
    if not counted:
        return out
    rows = {}
    entries = []
    for rec in block["records"]:
        kept = entry_fields({**block.get("tags", {}), **rec.get("tags", {})})
        spans = [(epoch_ms(a), epoch_ms(b)) for a, b in rec["spans"]]
        weights = [max(1, e - s) for s, e in spans]
        total_w = sum(weights)
        # What each model of the record files: its tokens and its dollars (or the record's, under no model).
        parts = []
        if "usage" in rec:
            for u in rec["usage"]:
                tok = {k: u["tokens"].get(k, 0) for k in ROW_TOKENS + ("cache_write",)}
                size = sum(tok.values())
                cost = u.get("cost_usd", 0)
                entries.append((u["model"], tok))
                if size > 0 or cost > 0:
                    parts.append({"model": model_name(u["model"]), "raw": u["model"], "tok": tok, "size": size, "cost": cost})
            parts.sort(key=lambda p: (-p["size"], p["model"]))
        elif rec.get("cost_usd", 0) > 0 and rec["calls"] > 0:
            parts.append({"model": "", "raw": None, "tok": {k: 0 for k in ROW_TOKENS + ("cache_write",)}, "size": 0,
                          "cost": rec["cost_usd"]})
        # else: calls and no dollars, or dollars and no calls: the reader files nothing for it
        turns = rec["calls"] or len(spans)
        for i, p in enumerate(parts):
            p["calls"] = max(1, turns - (len(parts) - 1)) if i == 0 else 1
        for p in parts:
            calls = split(p["calls"], weights)
            shares = {k: split(p["tok"][k], weights) for k in p["tok"]}
            for j, (_, end) in enumerate(spans):
                end_s = end // 1000
                bucket = end_s - end_s % BUCKET
                tok = {k: shares[k][j] for k in ROW_TOKENS}
                tok["cache_write_5m"] += shares["cache_write"][j]  # an unsplit write is priced as a 5-minute one
                usd = p["cost"] * weights[j] / total_w
                if not calls[j] and not any(tok.values()) and not usd:
                    continue
                key = (rec["id"], bucket, p["model"])
                row = rows.setdefault(key, {"record": rec["id"], "bucket": iso(bucket), "model": p["model"], "tokens": {k: 0 for k in ROW_TOKENS},
                                            **kept, "calls": 0, "usd": 0.0, "_raw": p["raw"], "_cost": p["cost"]})
                row["calls"] += calls[j]
                row["usd"] += usd
                for k in ROW_TOKENS:
                    row["tokens"][k] += tok[k]
    hours = {}
    for key in sorted(rows, key=lambda k: (k[1], k[0], k[2])):
        row = rows[key]
        raw, cost = row.pop("_raw"), row.pop("_cost")
        if raw is not None and pricer.knows(raw):
            row["basis"], row["points"], row["usd"] = "tokens", pricer.points(raw, row["tokens"]), None
        elif cost > 0:
            row["basis"], row["points"], row["assumed"] = "dollars", row["usd"] / USD_PER_POINT, 1.0
        else:
            row["basis"], row["points"], row["usd"] = "none", None, None
        out["rows"].append(row)
        hour = iso(int(datetime.fromisoformat(row["bucket"].replace("Z", "+00:00")).timestamp()) // 3600 * 3600)
        h = hours.setdefault(hour, {"hour": hour, "points_tokens": 0.0, "points_dollars": 0.0, "points": 0.0, "unpriced_calls": 0})
        if row["basis"] == "tokens":
            h["points_tokens"] += row["points"]
        elif row["basis"] == "dollars":
            h["points_dollars"] += row["points"]
        else:
            h["unpriced_calls"] += row["calls"]
        h["points"] = h["points_tokens"] + h["points_dollars"]
    out["hourly"] = [hours[h] for h in sorted(hours)]
    pub = block.get("publisher")
    if pub:
        resolved = all(pricer.knows(m) for m, _ in entries)
        if pub["table"] == TABLE_ID and resolved:
            mine = sum(pricer.points(m, {**{k: t.get(k, 0) for k in ROW_TOKENS}, **({"cache_write": t["cache_write"]} if t.get("cache_write") else {})})
                       for m, t in entries)
            theirs = pub["token_points"]
            bad = abs(mine - theirs) > 0.001 * max(mine, theirs)
            out["compare"] = {"result": "mismatched" if bad else "match", "reader_token_points": mine, "publisher_token_points": theirs}
        else:
            out["compare"] = {"result": "not_compared", "reader_token_points": None, "publisher_token_points": pub["token_points"]}
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--estimator", required=True, help="a claude-plan-usage-estimator clone")
    ap.add_argument("--fixtures", default=str(Path(__file__).resolve().parent.parent / "tests/fixtures/ports/usage-feed"))
    ap.add_argument("--check", action="store_true", help="write nothing; fail when an expected file differs")
    args = ap.parse_args()
    pricer = Pricer(Path(args.estimator))
    bad = 0
    for path in sorted(Path(args.fixtures).glob("valid-*.summary.json")):
        block = json.loads(path.read_text(encoding="utf-8"))["usage_feed"]
        expected = {"case": path.name[: -len(".summary.json")], **apply_rules(block, pricer)}
        text = json.dumps(expected, indent=2) + "\n"
        target = path.with_name(path.name.replace(".summary.json", ".expected.json"))
        if args.check:
            if not target.exists() or target.read_text(encoding="utf-8") != text:
                print(f"differs: {target.name}")
                bad += 1
        else:
            target.write_text(text, encoding="utf-8", newline="\n")
    print(f"estimator {pricer.commit}, table {TABLE_ID}", file=sys.stderr)
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
