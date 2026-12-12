// Checks the Week page's shimmer in real browser engines: Chromium and WebKit (Safari's engine, which the owner's
// iPhone uses; tools/ensure-webkit.sh installs it). It serves this checkout, opens week.html#demo with Shimmer on and
// the Session slice, and fails unless, in each engine:
//   - every Totals line of a moving group has a bar that runs its group's motion, and no other line moves;
//   - the Usage chart has a light for each moving group it draws, running;
//   - a group's bar and its chart light take the same time per pass (the owner: the bars must keep the chart's pace).
// Usage: node tools/check-motion.mjs [--webkit <folder from ensure-webkit.sh>]   (exit 0 when all hold)
// No network: the demo is built into the page.
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";
import { args } from "./page.mjs";

const root = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
const opts = args();
const { chromium, webkit } = createRequire(import.meta.url)("playwright");
const TYPES = { ".html": "text/html", ".js": "text/javascript", ".mjs": "text/javascript", ".json": "application/json" };

// Only files inside this checkout are served.
const server = http.createServer((req, res) => {
  const file = path.join(root, decodeURIComponent(new URL(req.url, "http://x").pathname));
  if (!file.startsWith(root + path.sep) || !fs.existsSync(file) || !fs.statSync(file).isFile()) { res.writeHead(404); res.end(); return; }
  res.writeHead(200, { "content-type": TYPES[path.extname(file)] || "application/octet-stream" });
  fs.createReadStream(file).pipe(res);
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const url = `http://127.0.0.1:${server.address().port}/week.html#demo`;

function webkitPath() {
  const dir = opts.webkit || process.env.WEBKIT_BROWSERS_PATH || path.join(process.env.HOME || "", ".cache/ms-playwright-webkit");
  const found = fs.existsSync(dir) ? fs.readdirSync(dir).filter((d) => d.startsWith("webkit-")).sort().map((d) => path.join(dir, d, "pw_run.sh")).filter((f) => fs.existsSync(f)) : [];
  return found.at(-1) || null;
}

async function check(name, type, executablePath) {
  const browser = await type.launch(executablePath ? { executablePath } : {});
  const problems = [];
  try {
    const page = await (await browser.newContext({ viewport: { width: 390, height: 844 } })).newPage();
    page.on("pageerror", (e) => problems.push(`page error: ${e.message}`));
    await page.addInitScript(() => {
      localStorage.setItem("sliceOrder", JSON.stringify(["session"]));
      localStorage.setItem("look", JSON.stringify({ patterns: true, vivid: true, shimmer: true }));
    });
    await page.goto(url);
    await page.waitForFunction(() => typeof state === "object" && state.doc && document.querySelector(".share i"));
    // Totals: scroll each line's bar into view, then read its animation.
    const bars = await page.evaluate(async () => {
      const moving = new Map(groups(state.dim, state.all).filter((g) => motionOf(g) !== null).map((g) => [g.key, g.motion]));
      const out = [];
      for (const li of document.querySelectorAll(".tree li, .bars li")) {
        const key = li.querySelector("[data-only]")?.dataset.only, bar = li.querySelector(".share i");
        if (!key || !bar) continue;
        bar.scrollIntoView({ block: "center" });
        await new Promise((r) => setTimeout(r, 250));
        const after = getComputedStyle(bar, "::after"), m = /\bmv-(\d+)\b/.exec(bar.className);
        out.push({ key, want: moving.get(key) ?? null, got: m ? Number(m[1]) : null, anim: after.animationName, seconds: parseFloat(after.animationDuration), state: after.animationPlayState });
      }
      return out;
    });
    if (!bars.length) problems.push("no Totals bars found");
    for (const b of bars) {
      if (b.want !== b.got) problems.push(`Totals bar ${b.key}: motion ${b.got}, its group has ${b.want}`);
      else if (b.want !== null && (b.anim === "none" || b.state !== "running")) problems.push(`Totals bar ${b.key}: not running (${b.anim} ${b.state})`);
    }
    // The Usage chart: the lights of its moving groups, and how long each takes per pass.
    const chart = await page.evaluate(async () => {
      const svg = [...document.querySelectorAll(".plot > svg:not(.mvl)")].find((s) => /against an even pace/i.test(s.getAttribute("aria-label") || ""));
      if (!svg) return null;
      svg.scrollIntoView({ block: "center" });
      await new Promise((r) => setTimeout(r, 600));
      return [...svg.parentNode.querySelectorAll(".mvl[data-motion]")].map((l) => {
        const a = l.getAnimations({ subtree: true });
        return { motion: Number(l.dataset.motion), running: a.filter((x) => x.playState === "running").length, seconds: a.length ? a[0].effect.getComputedTiming().duration / 1000 : null };
      });
    });
    if (!chart) problems.push("Usage chart not found");
    else {
      if (!chart.length) problems.push("Usage chart has no moving layers");
      for (const c of chart) if (!c.running) problems.push(`chart light for motion ${c.motion} is not running`);
      for (const b of bars.filter((x) => x.want !== null)) {
        const c = chart.find((x) => x.motion === b.want);
        if (c && c.seconds !== null && Math.abs(c.seconds - b.seconds) > 0.01) problems.push(`motion ${b.want}: bar ${b.seconds}s per pass, chart ${c.seconds}s`);
      }
    }
    console.log(`${name}: ${bars.filter((b) => b.want !== null).length} moving Totals bars of ${bars.length}, ${chart ? chart.length : 0} chart lights, ${problems.length} problems`);
  } finally {
    await browser.close();
  }
  return problems;
}

let failed = false;
try {
  const engines = [["chromium", chromium, null]];
  const wk = webkitPath();
  if (wk) engines.push(["webkit", webkit, wk]);
  else { console.log("webkit: not installed (run tools/ensure-webkit.sh)"); failed = true; }
  for (const [name, type, exe] of engines) {
    const problems = await check(name, type, exe);
    for (const p of problems) console.log(`  ${name}: ${p}`);
    if (problems.length) failed = true;
  }
} finally {
  server.close();
}
process.exitCode = failed ? 1 : 0;
