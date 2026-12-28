#!/bin/bash
# Build a trial copy without replacing the normal package or using a shell key.
set -euo pipefail
unset OPENAI_API_KEY ANTHROPIC_API_KEY
cd "$(dirname "$0")/.."

if (( $# )); then
  echo "Usage: Scripts/try.sh" >&2
  exit 2
fi
if [[ ! -f Sources/LiveBrain/LiveBrain.swift ]] || grep -q 'SKYSTEER_BRAIN' Sources/SkySteerApp/*.swift; then
  echo "This checkout is too old to build the current Glance app. Update it, then run Scripts/try.sh again." >&2
  exit 1
fi

require_quit() {
  if pgrep -x SkySteerApp >/dev/null; then
    echo "Glance is running. Choose Quit Glance in the menu bar, then run Scripts/try.sh again." >&2
    exit 1
  elif [[ $? != 1 ]]; then
    echo "Cannot check whether Glance is running. Stopping before launch." >&2
    exit 1
  fi
}

require_quit
out="$PWD/dist/try"
Scripts/package.sh --out "$out"
require_quit
echo "Starting Glance. Use the cursor icon in the menu bar to find Settings."
open --env OPENAI_API_KEY= --env ANTHROPIC_API_KEY= "$out/Glance.app"
