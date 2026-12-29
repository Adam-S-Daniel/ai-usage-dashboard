// Which row of a table (weights or list prices) stands for a model, as the collector decides it (Resolve-ModelKey and
// Get-FamilyNewestKey in collector/Timeline.psm1): the name with its suffixes taken off, the same key without regard to
// case, the longest key the name starts with, and only then the family's newest row by version number (5-10 is newer
// than 5-9). Returns the table's own key, or null.
const bare = (name) => String(name || "").replace(/\[.*\]$/, "").replace(/-\d{8}$/, "");

function resolveKey(keys, model) {
  const name = bare(model);
  if (keys.includes(name)) return name;
  const low = name.toLowerCase();
  const same = keys.find((k) => k.toLowerCase() === low);
  if (same) return same;
  return keys.filter((k) => low.startsWith(k.toLowerCase())).sort((a, b) => b.length - a.length)[0] ?? null;
}

function familyNewestKey(keys, model) {
  const family = bare(model).match(/^claude-([a-z]+)-/i);
  if (!family) return null;
  const prefix = `claude-${family[1]}-`.toLowerCase();
  const version = (k) => (bare(k).slice(prefix.length).match(/\d+/g) || []).map((n) => n.padStart(12, "0")).join("");
  const order = (a, b) => (version(a) < version(b) ? -1 : version(a) > version(b) ? 1 : 0);
  return keys.filter((k) => k.toLowerCase().startsWith(prefix)).sort().sort(order).at(-1) ?? null;
}

export function modelRow(table, model) {
  const keys = Object.keys(table);
  return resolveKey(keys, model) ?? familyNewestKey(keys, model);
}
