// Runs week.html's own script in node, so the tools here measure exactly what the page shows. Nothing is fetched but
// what a --gist needs from GitHub's raw gist host (the `fetch` below).
// None of the browser objects it needs to load is used for what is measured.
import fs from "node:fs";
import path from "node:path";
import vm from "node:vm";

export function args(argv = process.argv.slice(2)) {
  return Object.fromEntries(argv.reduce((out, a, i, all) => (a.startsWith("--") ? out.concat([[a.slice(2), all[i + 1]]]) : out), []));
}

export function page({ gist = false } = {}) {
  const html = fs.readFileSync(new URL("../week.html", import.meta.url), "utf8").replace(/\r\n?/g, "\n");
  const script = html.match(/<script>([\s\S]*?)<\/script>/i)[1];
  const el = () => ({ textContent: "", innerHTML: "", disabled: false, style: {}, clientWidth: 900, addEventListener() {} });
  const els = {};
  const ctx = {
    document: { querySelector: (s) => (els[s] ||= el()), querySelectorAll: () => [], addEventListener() {}, hidden: true },
    addEventListener() {}, history: null, setInterval() {}, setTimeout, clearTimeout, console, Date, Intl, atob, TextDecoder, Response, DecompressionStream,
    crypto: globalThis.crypto, URL, location: { hash: "" }, localStorage: { getItem: () => null, setItem() {} },
    // Offline, except what a gist needs from GitHub's raw host only, as the page itself takes it: a file its listing
    // cut short (over about 1 MB), and a sealed week's file.
    fetch: async (url, init) => {
      if (gist && new URL(url).hostname === "gist.githubusercontent.com") return fetch(url, init);
      throw new Error("offline");
    },
  };
  vm.createContext(ctx);
  vm.runInContext(script, ctx);
  return (code, input) => { ctx.input = input; return vm.runInContext(code, ctx); };
}

// --doc plain.json (one decrypted document) or --gist gist.json (`gh api gists/<id>` saved to a file, decrypted with
// the key from the dashboard link, the part after the dot, read from AI_USAGE_KEY).
export async function loadDoc(a) {
  if (a.doc) return page()("validate(input)", JSON.parse(fs.readFileSync(a.doc, "utf8")));
  if (a.gist) {
    const key = process.env.AI_USAGE_KEY;
    if (!key) throw new Error("Set AI_USAGE_KEY to the key part of the dashboard link.");
    return (await page({ gist: true })("open(input.files, input.key)", { files: JSON.parse(fs.readFileSync(a.gist, "utf8")).files, key })).doc;
  }
  throw new Error("Give --doc plain.json or --gist gist.json");
}

// One week as the page draws it, with every week the page could show: { run, doc, week, weeks }.
// --week N counts from the end (-1 the week still running), or names a week by the day it begins (2026-10-19).
// A week that has left the daily files is read from its sealed file and joined with the week on each side by the
// page's own needs() and join(): from the gist's own archive, or with --doc from --archive <folder>, the folder of
// block-<monday>.json files the collector keeps (~/.config/ai-usage/archive, or a copy of it).
export async function loadWeek(a) {
  const run = page({ gist: Boolean(a.gist) });
  let source;
  if (a.gist) {
    const key = process.env.AI_USAGE_KEY;
    if (!key) throw new Error("Set AI_USAGE_KEY to the key part of the dashboard link.");
    source = await run("open(input.files, input.key)", { files: JSON.parse(fs.readFileSync(a.gist, "utf8")).files, key });
  } else if (a.doc) {
    const doc = run("validate(input)", JSON.parse(fs.readFileSync(a.doc, "utf8").replace(/^\uFEFF/, "")));
    source = { doc, index: doc, parts: [doc], archive: null, local: new Map() };
    if (a.archive) {
      const blocks = [];
      for (const name of fs.readdirSync(a.archive).filter((n) => /^block-\d{4}-\d{2}-\d{2}\.json$/.test(n)).sort()) {
        const part = run("validate(input)", JSON.parse(fs.readFileSync(path.join(a.archive, name), "utf8").replace(/^\uFEFF/, "")));
        if (!Number.isFinite(part.from)) throw new Error("A sealed week does not say when it begins");
        // Its resets to the hour, as the published index lists them.
        const resets = [...new Set(part.meter.filter((m) => m[3] != null).map((m) => Math.round(m[3] / 3600) * 3600))].sort((x, y) => x - y);
        blocks.push({ from: part.from, name, resets });
        source.local.set(name, part);
      }
      source.archive = { blocks };
    }
  } else throw new Error("Give --doc plain.json or --gist gist.json");
  const weeks = run("weeks(input.doc, input.archive)", source);
  const named = /^\d{4}-\d{2}-\d{2}$/.test(a.week ?? "");
  const week = named ? weeks.find((w) => new Date(w.start * 1000).toISOString().slice(0, 10) === a.week) : weeks.at(Number(a.week ?? -1));
  if (!week) throw new Error("No such week");
  const need = source.archive ? run("needs(input.source, input.week)", { source, week }) : null;
  let doc = source.doc;
  if (need && source.local) doc = run("join(input.index, input.parts)", { index: source.index, parts: need.blocks.map((b) => source.local.get(b.name)).concat(need.recent ? source.parts : []) });
  else if (need) doc = await run("viewOf(input.source, input.need)", { source, need });
  return { run, doc, week, weeks };
}
