// Builds the series colors of week.html: the --s0 to --s23 custom properties, for the light theme, the dark one and a
// wide-gamut screen. Run `node tools/series-palette.mjs` and paste what it prints into the page's stylesheet.
//
// The colors are the points of a grid in OKLCH that stand farthest apart, picked one at a time, where "apart" is the
// smaller of the distance a full-color reader sees and 1.6 times the one left under protanopia or deuteranopia
// (Machado, Oliveira and Fernandes 2009, severity 1). The dark theme's step of each is near the same hue.
// A wide-gamut screen gets the same lightness and hue with as much more chroma as Display P3 holds, up to a third.
import { pathToFileURL } from "node:url";

export const COUNT = 24;
const lin = (v) => (v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4);
const gamma = (v) => (v <= 0.0031308 ? 12.92 * v : 1.055 * v ** (1 / 2.4) - 0.055);
const mul = (m, v) => m.map((r) => r[0] * v[0] + r[1] * v[1] + r[2] * v[2]);
// Linear sRGB of an OKLab color, and back (Ottosson).
const toRgb = ([L, a, b]) => {
  const l = (L + 0.3963377774 * a + 0.2158037573 * b) ** 3, m = (L - 0.1055613458 * a - 0.0638541728 * b) ** 3, s = (L - 0.0894841775 * a - 1.291485548 * b) ** 3;
  return [4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s, -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s, -0.0041960863 * l - 0.7034186147 * m + 1.707614701 * s];
};
const toLab = (rgb) => {
  const [l, m, s] = mul([[0.4122214708, 0.5363325363, 0.0514459929], [0.2119034982, 0.6806995451, 0.1073969566], [0.0883024619, 0.2817188376, 0.6299787005]], rgb).map(Math.cbrt);
  return [0.2104542553 * l + 0.793617785 * m - 0.0040720468 * s, 1.9779984951 * l - 2.428592205 * m + 0.4505937099 * s, 0.0259040371 * l + 0.7827717662 * m - 0.808675766 * s];
};
const P3 = [[0.8224621, 0.177538, 0], [0.0331941, 0.9668058, 0], [0.0170827, 0.0723974, 0.9105199]];
const PROTAN = [[0.152286, 1.052583, -0.204868], [0.114503, 0.786281, 0.099216], [-0.003882, -0.048116, 1.051998]];
const DEUTAN = [[0.367322, 0.860646, -0.227968], [0.280085, 0.672501, 0.047413], [-0.01182, 0.04294, 0.968881]];
const clamp = (v) => Math.max(0, Math.min(1, v));
const inside = (rgb) => rgb.every((v) => v >= -0.0005 && v <= 1.0005);
const lch = (L, C, h) => [L, C * Math.cos((h * Math.PI) / 180), C * Math.sin((h * Math.PI) / 180)];
const dist = (x, y) => 100 * Math.hypot(x[0] - y[0], x[1] - y[1], x[2] - y[2]);
export const rgbOfHex = (hex) => [1, 3, 5].map((i) => lin(parseInt(hex.slice(i, i + 2), 16) / 255));
const hexOf = (rgb) => "#" + rgb.map((v) => Math.round(255 * clamp(gamma(clamp(v)))).toString(16).padStart(2, "0")).join("");
// What three kinds of eye see of one color, for measuring how far apart two stand.
export const seen = (rgb) => [rgb, mul(PROTAN, rgb), mul(DEUTAN, rgb)].map((c) => toLab(c.map(clamp)));
export const apart = (a, b) => ({ full: dist(a[0], b[0]), cvd: Math.min(dist(a[1], b[1]), dist(a[2], b[2])) });
const score = (a, b) => { const d = apart(a, b); return Math.min(d.full, 1.6 * d.cvd); };

// A color as a wide-gamut screen gets it.
export function wide({ L, C, h }) {
  let c = C;
  while (c < C * 1.35 && inside(mul(P3, toRgb(lch(L, c + 0.004, h))))) c += 0.004;
  return `color(display-p3 ${mul(P3, toRgb(lch(L, c, h))).map((v) => +clamp(gamma(clamp(v))).toFixed(3)).join(" ")})`;
}
export function wideOfHex(hex) {
  const [L, a, b] = toLab(rgbOfHex(hex));
  return wide({ L, C: Math.hypot(a, b), h: (Math.atan2(b, a) * 180) / Math.PI });
}

export function palette() {
  const grid = [];
  for (const L of [0.42, 0.47, 0.52, 0.57, 0.62, 0.67, 0.72]) for (const C of [0.1, 0.13, 0.16, 0.19, 0.22]) for (let h = 0; h < 360; h += 6) {
    const rgb = toRgb(lch(L, C, h));
    if (inside(rgb)) grid.push({ L, C, h, eye: seen(rgb) });
  }
  const picked = [grid.find((c) => c.L === 0.52 && c.C === 0.13 && c.h === 252)];
  while (picked.length < COUNT) {
    let best = null, far = -1;
    for (const c of grid) { const d = Math.min(...picked.map((p) => score(c.eye, p.eye))); if (d > far) { far = d; best = c; } }
    picked.push(best);
  }
  // Move each in turn to a better place while that widens the narrowest gap it is part of.
  for (let pass = 0; pass < 20; pass++) for (let i = 0; i < picked.length; i++) {
    const others = picked.filter((_, j) => j !== i), gap = (c) => Math.min(...others.map((p) => score(c.eye, p.eye)));
    let far = gap(picked[i]);
    for (const c of grid) { const d = gap(c); if (d > far + 1e-9) { far = d; picked[i] = c; } }
  }
  // The dark theme has a step of its own for each: near the same hue, so a series reads as itself in either theme,
  // at whatever lighter level keeps the dark steps as far apart as the light ones.
  const night = [];
  for (const L of [0.52, 0.57, 0.62, 0.67, 0.72, 0.77, 0.82]) for (const C of [0.09, 0.12, 0.15, 0.18, 0.21]) for (let h = 0; h < 360; h += 3) {
    const rgb = toRgb(lch(L, C, h));
    if (inside(rgb)) night.push({ L, C, h, eye: seen(rgb) });
  }
  const turn = (a, b) => Math.abs(((a - b + 540) % 360) - 180);
  const near = picked.map((p) => night.filter((c) => turn(c.h, p.h) <= 15));
  const dim = picked.map((p, i) => near[i].reduce((best, c) => (Math.abs(c.L - p.L - 0.08) + Math.abs(c.C - p.C) + turn(c.h, p.h) / 100 < Math.abs(best.L - p.L - 0.08) + Math.abs(best.C - p.C) + turn(best.h, p.h) / 100 ? c : best)));
  for (let pass = 0; pass < 30; pass++) for (let i = 0; i < dim.length; i++) {
    const others = dim.filter((_, j) => j !== i), gap = (c) => Math.min(...others.map((p) => score(c.eye, p.eye)));
    let far = gap(dim[i]);
    for (const c of near[i]) { const d = gap(c); if (d > far + 1e-9) { far = d; dim[i] = c; } }
  }
  const light = picked, dark = dim;
  const hex = (c) => hexOf(toRgb(lch(c.L, c.C, c.h)));
  return { light: light.map(hex), dark: dark.map(hex), lightWide: light.map(wide), darkWide: dark.map(wide) };
}

if (import.meta.url === pathToFileURL(process.argv[1] || "").href) {
  // With the page's own surface colors (--c0 to --c9) as hex arguments, their wide-gamut forms are printed too.
  const own = process.argv.slice(2);
  if (own.length) console.log(own.map((h, i) => `--c${i}:${wideOfHex(h)}`).join(";") + ";");
  const p = palette(), line = (list) => list.map((c, i) => `--s${i}:${c}`).join(";") + ";";
  for (const [name, list] of Object.entries(p)) console.log(name + "\n  " + line(list));
  for (const mode of ["light", "dark"]) {
    const eyes = p[mode].map((h) => seen(rgbOfHex(h))), pairs = eyes.flatMap((a, i) => eyes.slice(i + 1).map((b) => apart(a, b)));
    console.log(`${mode}: closest pair ${Math.min(...pairs.map((d) => d.full)).toFixed(1)} full color, ${Math.min(...pairs.map((d) => d.cvd)).toFixed(1)} protan/deutan`);
  }
}

// The series colors whose groups stay still under Shimmer: the owner asked (2026-12-10) for some not to move, so long
// as those are very distinct from each other. Chosen greedily, each next color the one farthest by eye (full-color
// distance, in whichever theme puts the two closer) from those already chosen, never a pair the color-blind would
// see as closer than the palette's own floor (5).
export function stillColors(made = palette(), count = 6) {
  const eyes = [made.light, made.dark].map((colors) => colors.map((h) => seen(rgbOfHex(h))));
  const full = (i, j) => Math.min(...eyes.map((e) => apart(e[i], e[j]).full));
  const cvd = (i, j) => Math.min(...eyes.map((e) => apart(e[i], e[j]).cvd));
  const d = (i, j) => (cvd(i, j) >= 5 ? full(i, j) : 0);
  let best = [0, 1];
  for (let i = 0; i < COUNT; i++) for (let j = i + 1; j < COUNT; j++) if (d(i, j) > d(...best)) best = [i, j];
  const chosen = [...best];
  while (chosen.length < count) {
    let next = -1, far = -1;
    for (let i = 0; i < COUNT; i++) if (!chosen.includes(i)) { const near = Math.min(...chosen.map((j) => d(i, j))); if (near > far) { far = near; next = i; } }
    chosen.push(next);
  }
  const least = (pairs, f) => Math.min(...pairs.map(([i, j]) => f(i, j)));
  const among = chosen.flatMap((i, n) => chosen.slice(n + 1).map((j) => [i, j]));
  const every = Array.from({ length: COUNT }, (_, i) => Array.from({ length: COUNT - i - 1 }, (_, k) => [i, i + k + 1])).flat();
  return { still: chosen.sort((a, b) => a - b), apartAtLeast: least(among, full), paletteAtLeast: least(every, full), colorBlindAtLeast: least(among, cvd) };
}
