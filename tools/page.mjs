// Runs week.html's own script in node, offline, so the tools here measure exactly what the page shows.
// None of the browser objects it needs to load is used for what is measured.
import fs from "node:fs";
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
    // Offline, except that a gist may need a file its listing cut short (over about 1 MB), from GitHub's raw host
    // only, as the page itself does.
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
