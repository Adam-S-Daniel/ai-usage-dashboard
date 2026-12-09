#!/usr/bin/env bash
# Installs PowerShell (pwsh) when it cannot be found, so the suites that run the
# collector's modules never skip. Linux x64/arm64 only; elsewhere install it by hand.
# Usage: tools/ensure-pwsh.sh   (prints the path of pwsh on success)
set -euo pipefail

known=(/snap/bin/pwsh /usr/bin/pwsh /usr/local/bin/pwsh /opt/microsoft/powershell/7/pwsh "$HOME/.local/powershell/pwsh")
found() {
  if command -v pwsh >/dev/null 2>&1; then command -v pwsh; return 0; fi
  local p
  for p in "${known[@]}"; do [[ -x "$p" ]] && { printf '%s\n' "$p"; return 0; }; done
  return 1
}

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
curl -fsSL -o "$tmp/pwsh.tgz" "https://github.com/PowerShell/PowerShell/releases/download/$tag/powershell-${tag#v}-linux-$arch.tar.gz"
rm -rf "$dest"
mkdir -p "$dest"
tar -xzf "$tmp/pwsh.tgz" -C "$dest"
chmod +x "$dest/pwsh"
mkdir -p "$HOME/.local/bin"
ln -sf "$dest/pwsh" "$HOME/.local/bin/pwsh"
printf '%s\n' "$dest/pwsh"
