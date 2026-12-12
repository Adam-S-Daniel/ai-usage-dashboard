#!/usr/bin/env bash
# Installs Playwright's WebKit (Safari's engine) so tools/check-motion.mjs can check the Week page's motion the way an
# iPhone draws it. Linux only. It uses the Playwright that `node` resolves (the cloud image has one in
# /opt/node-tools) and its own browser folder, so the Chromium already installed is left alone. As root with apt-get
# it also installs the system libraries WebKit needs; otherwise it prints them.
# Usage: tools/ensure-webkit.sh   (prints the folder to pass as PLAYWRIGHT_BROWSERS_PATH)
set -euo pipefail

[[ "$(uname -s)" == Linux ]] || { echo "Linux only; on a Mac, Safari itself is the better check" >&2; exit 1; }
pw=$(node -e 'console.log(require.resolve("playwright/cli.js"))' 2>/dev/null) || pw=$(node -e 'console.log(require("path").join(require("path").dirname(require.resolve("playwright")), "cli.js"))' 2>/dev/null) \
  || { echo "playwright not found by node; set NODE_PATH to a node_modules that has it" >&2; exit 1; }
dest=${WEBKIT_BROWSERS_PATH:-$HOME/.cache/ms-playwright-webkit}
mkdir -p "$dest"

libs=(libgtk-4-1 libgraphene-1.0-0 libevent-2.1-7 libgstreamer-gl1.0-0 libgstreamer-plugins-bad1.0-0 libavif16
  libwayland-server0 libmanette-0.2-0 libenchant-2-2 libsecret-1-0 libgles2 gstreamer1.0-plugins-base
  gstreamer1.0-plugins-good libwoff1 libharfbuzz-icu0 libhyphen0 libflite1)
if [[ $(id -u) -eq 0 ]] && command -v apt-get >/dev/null 2>&1; then
  apt-get update -qq >/dev/null
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${libs[@]}" >/dev/null
else
  echo "If WebKit will not start, install: ${libs[*]}" >&2
fi

PLAYWRIGHT_BROWSERS_PATH="$dest" node "$pw" install webkit >&2
printf '%s\n' "$dest"
