#!/usr/bin/env bash
set -euo pipefail

# Build and assemble a locally double-clickable Open Voice Cursor.app bundle.
# Usage:
#   Scripts/package.sh [--out <dir>] [--open] [--skip-cli]
# --skip-cli is accepted for older callers and does nothing: there is no CLI to build.
# Environment:
#   CODESIGN_IDENTITY   Signing identity passed to codesign. Defaults to auto-detecting a
#                       valid "SkySteer Local Development", "Apple Development", or
#                       "Developer ID Application" certificate (so macOS preserves TCC
#                       permissions across rebuilds), falling back to "-" (ad-hoc).

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${ROOT_DIR}/dist"
OPEN_AFTER=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --out)
      [[ $# -ge 2 ]] || { echo "Error: --out requires a directory argument." >&2; exit 2; }
      OUT_DIR="$2"
      shift 2
      ;;
    --open)
      OPEN_AFTER=1
      shift
      ;;
    --skip-cli)
      shift
      ;;
    -h|--help)
      sed -n '4,12s/^# //p' "$0"
      exit 0
      ;;
    *)
      echo "Error: unknown option '$1'." >&2
      exit 2
      ;;
  esac
done

cd "$ROOT_DIR"

echo "[1/5] Building SkySteerApp (release)..."
swift build -c release --product SkySteerApp

BIN_DIR="$(swift build -c release --show-bin-path)"
APP_BIN="${BIN_DIR}/SkySteerApp"

if [[ ! -x "$APP_BIN" ]]; then
  echo "Error: release binary not found at $APP_BIN" >&2
  exit 1
fi

APP_BUNDLE="${OUT_DIR}/Open Voice Cursor.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"

echo "[2/5] Assembling ${APP_BUNDLE}..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"

cp "$APP_BIN" "${MACOS_DIR}/SkySteerApp"
chmod +x "${MACOS_DIR}/SkySteerApp"
printf 'APPL????' > "${CONTENTS_DIR}/PkgInfo"

if [[ -f "${ROOT_DIR}/Support/Info.plist" ]]; then
  echo "      Using Support/Info.plist"
  cp "${ROOT_DIR}/Support/Info.plist" "${CONTENTS_DIR}/Info.plist"
else
  echo "      Support/Info.plist not found; generating default Info.plist"
  cat > "${CONTENTS_DIR}/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>Open Voice Cursor</string>
  <key>CFBundleExecutable</key>
  <string>SkySteerApp</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>io.github.withalignai.skysteer</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Open Voice Cursor</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSScreenCaptureUsageDescription</key>
  <string>Open Voice Cursor captures your main display to plan and verify actions before clicking.</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>Open Voice Cursor uses the microphone only when you talk to issue voice commands.</string>
</dict>
</plist>
PLIST
fi

if [[ -d "${ROOT_DIR}/Support/Assets" ]]; then
  echo "      Copying Support/Assets into Contents/Resources"
  cp -R "${ROOT_DIR}/Support/Assets/." "${RESOURCES_DIR}/"
fi

# The commit the bundle was built from, so a trace or recording from another Mac says which version ran.
REVISION="unknown"
if git -C "$ROOT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  REVISION="$(git -C "$ROOT_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"
  if [[ "$REVISION" != "unknown" && -n "$(git -C "$ROOT_DIR" status --porcelain 2>/dev/null)" ]]; then
    REVISION="${REVISION}-dirty"
  fi
fi
echo "      Build revision: ${REVISION}"
/usr/libexec/PlistBuddy -c "Delete :SkySteerRevision" "${CONTENTS_DIR}/Info.plist" >/dev/null 2>&1 || true
/usr/libexec/PlistBuddy -c "Add :SkySteerRevision string ${REVISION}" "${CONTENTS_DIR}/Info.plist"

echo "[3/5] Validating Info.plist..."
plutil -lint "${CONTENTS_DIR}/Info.plist"

BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${CONTENTS_DIR}/Info.plist" 2>/dev/null || echo 'io.github.withalignai.skysteer')"
BUNDLE_EXEC="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "${CONTENTS_DIR}/Info.plist" 2>/dev/null || echo 'SkySteerApp')"

if [[ ! -x "${MACOS_DIR}/${BUNDLE_EXEC}" ]]; then
  echo "Error: CFBundleExecutable '${BUNDLE_EXEC}' does not exist or is not executable in ${MACOS_DIR}" >&2
  exit 1
fi

list_signing_candidates() {
  # Parse `security find-identity -v -p codesigning` from stdin and print
  # `<tier>\t<sha1>\t<name>` sorted by priority tier then SHA-1 hash.
  awk '
    /CSSMERR_/ { next }
    /^[[:space:]]*[0-9]+\)[[:space:]]+[0-9A-Fa-f]+[[:space:]]+"[^"]+"[[:space:]]*$/ {
      hash = $2
      if (length(hash) != 40) { next }
      first = index($0, "\"")
      rest = substr($0, first + 1)
      last = index(rest, "\"")
      name = substr(rest, 1, last - 1)
      tier = 0
      if (name == "SkySteer Local Development") {
        tier = 2
      } else if (index(name, "Apple Development:") == 1) {
        tier = 3
      } else if (index(name, "Developer ID Application:") == 1) {
        tier = 1
      }
      if (tier > 0) {
        printf "%d\t%s\t%s\n", tier, hash, name
      }
    }
  ' | LC_ALL=C sort -t $'\t' -k1,1n -k2,2
}

cert_is_unrevoked() {
  local target_hash="$1"
  local tmp_cert
  tmp_cert="$(mktemp)"
  security find-certificate -a -Z -p 2>/dev/null | awk -v target="$target_hash" '
    /^SHA-1 hash:/ { match_h = (toupper($3) == toupper(target)) }
    match_h && /-----BEGIN CERTIFICATE-----/, /-----END CERTIFICATE-----/ { print }
  ' > "$tmp_cert"
  local ok=1
  if [[ -s "$tmp_cert" ]] && security verify-cert -q -p codeSign -R ocsp -R offline -c "$tmp_cert" >/dev/null 2>&1; then
    ok=0
  fi
  rm -f "$tmp_cert"
  return "$ok"
}

# Pin a signing identity per checkout to prevent silent ad-hoc downgrades on updates.
if [[ -z "${CODESIGN_IDENTITY:-}" ]]; then
  CODESIGN_IDENTITY="$(git config --local --get voicecursor.signingIdentity 2>/dev/null || true)"
fi
SIGN_IDENTITY=""
SIGN_LABEL=""
AUTO_DETECTED_SIGNING=0

if [[ -n "${CODESIGN_IDENTITY:-}" && "${CODESIGN_IDENTITY}" != "auto" ]]; then
  SIGN_IDENTITY="${CODESIGN_IDENTITY}"
  SIGN_LABEL="${CODESIGN_IDENTITY}"
else
  AUTO_DETECTED_SIGNING=1
  if command -v security >/dev/null 2>&1; then
    while IFS=$'\t' read -r _tier cand_hash cand_name; do
      [[ -n "$cand_hash" ]] || continue
      if cert_is_unrevoked "$cand_hash"; then
        SIGN_IDENTITY="$cand_hash"
        SIGN_LABEL="$cand_name"
        break
      fi
    done < <(security find-identity -v -p codesigning 2>/dev/null | list_signing_candidates || true)
  fi
  if [[ -z "$SIGN_IDENTITY" ]]; then
    SIGN_IDENTITY="-"
    SIGN_LABEL="ad-hoc (-)"
  fi
fi

SIGN_OPTIONS=()
if [[ "$SIGN_IDENTITY" != "-" ]]; then
  SIGN_OPTIONS=(--options runtime --entitlements "$ROOT_DIR/Support/Voice.entitlements")
fi
echo "[4/5] Signing bundle (identity='${SIGN_LABEL}', identifier='${BUNDLE_ID}')..."
if ! codesign --force --deep ${SIGN_OPTIONS[@]+"${SIGN_OPTIONS[@]}"} --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" "$APP_BUNDLE"; then
  if [[ "$AUTO_DETECTED_SIGNING" -eq 1 && "$SIGN_IDENTITY" != "-" ]]; then
    echo "Warning: signing with auto-detected identity '${SIGN_LABEL}' failed; falling back to ad-hoc signing ('-')." >&2
    SIGN_IDENTITY="-"
    SIGN_LABEL="ad-hoc (-)"
    codesign --force --deep --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" "$APP_BUNDLE"
  else
    exit 1
  fi
fi

echo "[5/5] Verifying bundle structure and code signature..."
codesign --verify --deep --strict "$APP_BUNDLE"
file "${MACOS_DIR}/${BUNDLE_EXEC}"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
  echo "Note: ad-hoc signing changes the app's code hash on every rebuild, so macOS will ask for permissions again."
  echo "      Use an Apple Development certificate, create a 'SkySteer Local Development' Code Signing certificate in Keychain Access, or set CODESIGN_IDENTITY."
fi

echo ""
echo "Package ready: ${APP_BUNDLE}"
echo "Launch with:   open \"${APP_BUNDLE}\""

if [[ "$OPEN_AFTER" -eq 1 ]]; then
  open "$APP_BUNDLE"
fi
