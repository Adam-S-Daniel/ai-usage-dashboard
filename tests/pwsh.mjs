// Finds PowerShell for the suites that run the collector's modules. A missing pwsh is a
// failure, never a skip: it is installable anywhere (tools/ensure-pwsh.sh), and a skipped
// test looks like a pass. Non-login shells often lack /snap/bin on PATH, so known
// install locations are tried too.
import fs from "node:fs";
import os from "node:os";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";

const KNOWN = [
  "/snap/bin/pwsh", "/usr/bin/pwsh", "/usr/local/bin/pwsh", "/opt/microsoft/powershell/7/pwsh",
  `${os.homedir()}/.local/powershell/pwsh`, `${os.homedir()}/.local/bin/pwsh`,
  "C:\\Program Files\\PowerShell\\7\\pwsh.exe",
];
let cached, failure, lastProbe = "";

function works(p) {
  const r = spawnSync(p, ["-NoProfile", "-Command", "1"], { encoding: "utf8", timeout: 60000 });
  lastProbe = r.error?.message ?? r.stderr?.trim() ?? "";
  return !r.error && r.status === 0;
}
function locate() {
  if (works("pwsh")) return "pwsh";
  return KNOWN.find((p) => fs.existsSync(p) && works(p));
}

export function pwshPath() {
  if (cached) return cached;
  if (failure) throw failure;
  let p = locate();
  if (!p && process.platform === "linux") {
    const script = fileURLToPath(new URL("../tools/ensure-pwsh.sh", import.meta.url));
    const r = spawnSync("bash", [script], { encoding: "utf8", stdio: ["ignore", "pipe", "inherit"], timeout: 900000 });
    if (r.status === 0) p = locate();
  }
  if (!p) {
    failure = new Error(`pwsh (PowerShell 7) was not found or does not run, and could not be installed (${lastProbe.slice(0, 300)}); run tools/ensure-pwsh.sh or install it (the tarball build needs libicu). These tests must not be skipped.`);
    throw failure;
  }
  return (cached = p);
}
