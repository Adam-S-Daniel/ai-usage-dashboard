// Checks the Week page's shimmer in real browser engines: Chromium and WebKit (Safari's engine, which the owner's
// iPhone uses; tools/ensure-webkit.sh installs it). It serves this checkout, opens week.html#demo with Shimmer on and
// the Session slice, and fails unless, in each engine:
//   - every Totals line of a moving group has a bar that runs its group's motion, and no other line moves;
//   - the Usage chart has a light for each moving group it draws, running;
//   - a group's swatch light, bar light and chart light cross at the same speed, in pixels a second, measured for the
//     swatch and bar from where the engine has moved the light between two readings (the owner: three speeds was wrong).
// That is the "Groups apart" motion. For the default, "What is in use now", it scrolls the page and fails unless every
// light on it (swatches, bars, chart bands) is the same width and stands where the page's one light for its group should
// be at that moment, whatever its mark's size, and only groups in use in the last hour are lit.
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

async function checkLive(name, type, executablePath) {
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
    const seen = await page.evaluate(async () => {
      const m = MOTIONS[LIVE], lit = state.groups.filter((g) => motionOf(g) !== null), left = document.querySelector("#app").getBoundingClientRect().left, out = [];
      const shift = (style) => new DOMMatrixReadOnly(style.transform).e;
      const note = (what, w, h, lead, x, light) => {
        const u = (((document.timeline.currentTime / 1000 + lead) / m.period) % 1 + 1) % 1, off = Math.abs(x - left - (m.lane * u - LIGHT));
        out.push({ what, w, h, light, off: Math.min(off, Math.abs(m.lane - off)) });
      };
      for (let y = 0; y < document.documentElement.scrollHeight; y += 500) {
        scrollTo(0, y);
        await new Promise((r) => setTimeout(r, 300));
        for (const el of document.querySelectorAll(".mv.vis")) {
          const r = el.getBoundingClientRect(), s = getComputedStyle(el, "::after");
          note(el.closest(".share") ? "bar" : "swatch", r.width, r.height, parseFloat(el.style.getPropertyValue("--mvo")) || 0, r.left + shift(s), parseFloat(s.width));
        }
        for (const l of document.querySelectorAll("div.mvl")) {
          const r = l.getBoundingClientRect(), s = getComputedStyle(l.firstChild), g = lit.find((g) => l.dataset.key === g.key);
          note("chart", r.width, r.height, g ? leadOf(g) : NaN, r.left + shift(s), parseFloat(s.width));
        }
      }
      return { out, lit: lit.length, light: LIGHT };
    });
    if (!seen.lit) problems.push("no group is in use");
    for (const what of ["swatch", "bar", "chart"]) if (!seen.out.some((x) => x.what === what)) problems.push(`no ${what} is lit`);
    for (const x of seen.out) if (x.light !== seen.light || !(x.off < 2)) problems.push(`${x.what} ${x.w.toFixed(1)}x${x.h.toFixed(1)}: light ${x.light} px wide, ${x.off.toFixed(1)} px from where it should be`);
    const wide = seen.out.map((x) => x.w), tall = seen.out.map((x) => x.h);
    console.log(`${name}, in use now: ${seen.lit} groups, ${seen.out.length} lights on marks ${Math.min(...wide).toFixed(0)} to ${Math.max(...wide).toFixed(0)} px wide and ${Math.min(...tall).toFixed(0)} to ${Math.max(...tall).toFixed(0)} tall, at most ${Math.max(...seen.out.map((x) => x.off)).toFixed(2)} px out, ${problems.length} problems`);
  } finally {
    await browser.close();
  }
  return problems;
}

async function check(name, type, executablePath) {
  const browser = await type.launch(executablePath ? { executablePath } : {});
  const problems = [];
  let compared = 0;
  try {
    const page = await (await browser.newContext({ viewport: { width: 390, height: 844 } })).newPage();
    page.on("pageerror", (e) => problems.push(`page error: ${e.message}`));
    await page.addInitScript(() => {
      localStorage.setItem("sliceOrder", JSON.stringify(["session"]));
      localStorage.setItem("look", JSON.stringify({ patterns: true, vivid: true, shimmer: true }));
      localStorage.setItem("motionLab", JSON.stringify({ shows: "apart" }));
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
        const mo = m ? MOTIONS[m[1]] : null, seconds = parseFloat(after.animationDuration);
        // How fast a mark's light crosses, in pixels a second: where the engine has it now and a little later. Of
        // three readings the nearer pair is taken, since the light may start over between two of them.
        const speedOf = async (el) => {
          // Read at the start of a frame, where the page's clock and the light's place are of the same moment.
          const at = async () => { await new Promise((r) => requestAnimationFrame(r)); const t = new DOMMatrixReadOnly(getComputedStyle(el, "::after").transform); return [t.e, t.f, document.timeline.currentTime]; };
          const seen = [await at()];
          for (let k = 0; k < 2; k++) { await new Promise((r) => setTimeout(r, 200)); seen.push(await at()); }
          return Math.min(...[0, 1].map((k) => Math.hypot(seen[k + 1][0] - seen[k][0], seen[k + 1][1] - seen[k][1]) / ((seen[k + 1][2] - seen[k][2]) / 1000)));
        };
        const chip = [...li.querySelectorAll(".mv")].find((el) => el !== bar && m && el.classList.contains(`mv-${m[1]}`));
        const moves = mo && mo.kind !== "ripple" && after.animationName !== "none";
        out.push({ key, want: moving.get(key) ?? null, got: m ? Number(m[1]) : null, anim: after.animationName, seconds, speed: moves ? await speedOf(bar) : null, chip: moves && chip ? await speedOf(chip) : null, state: after.animationPlayState });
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
        const x = (f) => Number(/translateX\((-?[\d.]+)px\)/.exec(f.transform || "")?.[1]), k = a.length ? a[0].effect.getKeyframes() : [];
        const seconds = a.length ? a[0].effect.getComputedTiming().duration / 1000 : null, run = k.length > 1 ? Math.abs(x(k[k.length - 1]) - x(k[0])) : NaN;
        return { motion: Number(l.dataset.motion), running: a.filter((y) => y.playState === "running").length, seconds, speed: Number.isFinite(run) && seconds ? run / seconds : null };
      });
    });
    if (!chart) problems.push("Usage chart not found");
    else {
      if (!chart.length) problems.push("Usage chart has no moving layers");
      for (const c of chart) if (!c.running) problems.push(`chart light for motion ${c.motion} is not running`);
      for (const b of bars.filter((x) => x.want !== null)) {
        const c = chart.find((x) => x.motion === b.want);
        if (!c || c.speed === null || b.speed === null) continue;
        compared++;
        if (Math.abs(c.speed - b.speed) > 0.05 * c.speed) problems.push(`motion ${b.want}: bar light ${b.speed.toFixed(1)} px/s, chart ${c.speed.toFixed(1)} px/s`);
        if (b.chip === null) problems.push(`Totals line ${b.key}: no moving swatch found`);
        else if (Math.abs(c.speed - b.chip) > 0.05 * c.speed) problems.push(`motion ${b.want}: swatch light ${b.chip.toFixed(1)} px/s, chart ${c.speed.toFixed(1)} px/s`);
      }
    }
    if (!compared) problems.push("no bar's speed could be compared with its chart light's");
    console.log(`${name}: ${bars.filter((b) => b.want !== null).length} moving Totals bars of ${bars.length}, ${chart ? chart.length : 0} chart lights, ${compared} speeds compared, ${problems.length} problems`);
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
  // The engines and the two motions are checked side by side.
  const runs = await Promise.all(engines.flatMap(([name, type, exe]) => [check, checkLive].map(async (one) => [name, await one(name, type, exe)])));
  for (const [name, problems] of runs) {
    for (const p of problems) console.log(`  ${name}: ${p}`);
    if (problems.length) failed = true;
  }
} finally {
  server.close();
}
process.exitCode = failed ? 1 : 0;
