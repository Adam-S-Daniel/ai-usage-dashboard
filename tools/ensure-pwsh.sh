#!/usr/bin/env bash
# Installs PowerShell (pwsh) when it cannot be found, so the suites that run the
# collector's modules never skip. Linux x64/arm64 only; elsewhere install it by hand.
# Usage: tools/ensure-pwsh.sh   (prints the path of pwsh on success)
set -euo pipefail

known=(/snap/bin/pwsh /usr/bin/pwsh /usr/local/bin/pwsh /opt/microsoft/powershell/7/pwsh "$HOME/.local/powershell/pwsh")
found() {
  if command -v pwsh >/dev/null 2>&1 && timeout 60 pwsh -NoProfile -Command 1 >/dev/null 2>&1; then command -v pwsh; return 0; fi
  local p
  for p in "${known[@]}"; do
    if [[ -x "$p" ]] && timeout 60 "$p" -NoProfile -Command 1 >/dev/null 2>&1; then printf '%s\n' "$p"; return 0; fi
  done
  return 1
}

# Parallel test processes may both get here; one install at a time, and re-check inside the lock.
mkdir -p "$HOME/.local"
exec 9>"$HOME/.local/.ensure-pwsh.lock"
flock -w 600 9
if found; then exit 0; fi


[[ "$(uname -s)" == Linux ]] || { echo "pwsh not found; install PowerShell 7 for this OS" >&2; exit 1; }
case "$(uname -m)" in
  x86_64) arch=x64 ;;
  aarch64|arm64) arch=arm64 ;;
  *) echo "unsupported CPU: $(uname -m)" >&2; exit 1 ;;
esac

# Pinned: the /releases/latest redirect is refused by some proxies. Override with PWSH_VERSION.
ver=${PWSH_VERSION:-7.6.0}
[[ "$ver" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "bad PWSH_VERSION" >&2; exit 1; }
tag=v$ver

dest="$HOME/.local/powershell"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
curl -fsSL --connect-timeout 15 --max-time 300 --retry 2 -o "$tmp/pwsh.tgz" "https://github.com/PowerShell/PowerShell/releases/download/$tag/powershell-${tag#v}-linux-$arch.tar.gz"
staging=$(mktemp -d "$HOME/.local/powershell.XXXXXX")
trap 'rm -rf "$tmp" "$staging"' EXIT
tar -xzf "$tmp/pwsh.tgz" -C "$staging"
chmod +x "$staging/pwsh"
rm -rf "$dest"
mv "$staging" "$dest"
mkdir -p "$HOME/.local/bin"
ln -sf "$dest/pwsh" "$HOME/.local/bin/pwsh"
printf '%s\n' "$dest/pwsh"
