#!/usr/bin/env bash
set -euo pipefail

# Build, Ad-Hoc sign, upload to private Cloudflare R2, and mint HMAC-signed OTA install links
# (~40s end-to-end, works over 5G anywhere without LAN or TestFlight processing wait).
# Reusable for TermBridge AND any other Xcode iOS app (--project / --workspace / --scheme).
#
# Local credentials/config (never committed):
#   ~/.termbridge/testflight.env  (APPLE_TEAM_ID, ASC_KEY_ID, ASC_ISSUER_ID, ASC_KEY_PATH)
#   ~/.termbridge/ota.env         (TB_OTA_BASE_URL, TB_OTA_SIGNING_SECRET, TB_OTA_R2_BUCKET)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${IOS_DIR}/.." && pwd)"
TESTFLIGHT_ENV="${TESTFLIGHT_ENV_FILE:-${HOME}/.termbridge/testflight.env}"
OTA_ENV="${OTA_ENV_FILE:-${HOME}/.termbridge/ota.env}"
COUNTER_FILE="${HOME}/.termbridge/ota-build-counters.json"
OTA_STATE_FILE="${HOME}/.termbridge/ios-ota.json"

[[ -f "${TESTFLIGHT_ENV}" ]] && source "${TESTFLIGHT_ENV}"
[[ -f "${OTA_ENV}" ]] && source "${OTA_ENV}"

PROJECT_PATH="${IOS_DIR}/Termbridge.xcodeproj"
WORKSPACE_PATH=""
SCHEME="Termbridge"
BUNDLE_ID_OVERRIDE=""
TITLE_OVERRIDE=""
MARKETING_VERSION="${MARKETING_VERSION:-}"
BUILD_NUMBER="${BUILD_NUMBER:-}"
NOTES="${OTA_NOTES:-}"
TTL_SECONDS="${TB_OTA_TTL_SECONDS:-604800}"
SKIP_XCODEGEN=0
DRY_RUN="${DRY_RUN:-0}"
KEEP_ARTIFACTS="${KEEP_ARTIFACTS:-0}"
EXTRA_BUILD_SETTINGS=()

usage() {
  cat <<'EOF'
Usage: ios/scripts/upload-ota.sh [options]

Options:
  --project <path.xcodeproj>    Xcode project path (default: ios/Termbridge.xcodeproj)
  --workspace <path.xcworkspace> Xcode workspace path (overrides --project)
  --scheme <name>               Xcode scheme name (default: Termbridge)
  --bundle-id <id>              Override bundle identifier (auto-detected from built app)
  --title <name>                Override display title (auto-detected from built app)
  --version <x.y.z>             Override MARKETING_VERSION
  --build <n>                   Override CURRENT_PROJECT_VERSION (default: auto-increment)
  --build-setting <KEY=VAL>     Extra xcodebuild archive override (repeatable)
  --notes <text>                Optional release notes shown on install page / in-app updater
  --ttl <seconds>               Link validity window in seconds (default: 604800 = 7 days)
  --skip-xcodegen               Skip xcodegen generate even if project.yml exists
  --dry-run                     Build & verify Ad-Hoc IPA without uploading
  --keep-artifacts              Keep temporary archive/export directory
  -h, --help                    Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --project) PROJECT_PATH="$2"; shift 2 ;;
    --workspace) WORKSPACE_PATH="$2"; shift 2 ;;
    --scheme) SCHEME="$2"; shift 2 ;;
    --bundle-id) BUNDLE_ID_OVERRIDE="$2"; shift 2 ;;
    --title) TITLE_OVERRIDE="$2"; shift 2 ;;
    --version) MARKETING_VERSION="$2"; shift 2 ;;
    --build) BUILD_NUMBER="$2"; shift 2 ;;
    --build-setting) EXTRA_BUILD_SETTINGS+=("$2"); shift 2 ;;
    --notes) NOTES="$2"; shift 2 ;;
    --ttl) TTL_SECONDS="$2"; shift 2 ;;
    --skip-xcodegen) SKIP_XCODEGEN=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --keep-artifacts) KEEP_ARTIFACTS=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [[ -z "${APPLE_TEAM_ID:-}" ]]; then
  APPLE_TEAM_ID="$(
    security find-identity -v -p codesigning 2>/dev/null \
      | sed -n 's/.*"Apple Distribution:.*(\([A-Z0-9]\{10\}\))".*/\1/p' \
      | head -n 1
  )"
fi
[[ -n "${APPLE_TEAM_ID:-}" ]] || { echo "Error: APPLE_TEAM_ID is required" >&2; exit 1; }

if [[ "${DRY_RUN}" != "1" ]]; then
  [[ -n "${TB_OTA_BASE_URL:-}" ]] || { echo "Error: TB_OTA_BASE_URL is required (set in ${OTA_ENV})" >&2; exit 1; }
  [[ -n "${TB_OTA_SIGNING_SECRET:-}" ]] || { echo "Error: TB_OTA_SIGNING_SECRET is required (set in ${OTA_ENV})" >&2; exit 1; }
  [[ -n "${TB_OTA_R2_BUCKET:-}" ]] || { echo "Error: TB_OTA_R2_BUCKET is required (set in ${OTA_ENV})" >&2; exit 1; }
fi

if [[ -n "${WORKSPACE_PATH}" ]]; then
  TARGET_DIR="$(cd "$(dirname "${WORKSPACE_PATH}")" && pwd)"
  CONTAINER_ARGS=(-workspace "${WORKSPACE_PATH}")
else
  TARGET_DIR="$(cd "$(dirname "${PROJECT_PATH}")" && pwd)"
  CONTAINER_ARGS=(-project "${PROJECT_PATH}")
fi

if [[ "${SKIP_XCODEGEN}" != "1" && -f "${TARGET_DIR}/project.yml" ]] && command -v xcodegen >/dev/null 2>&1; then
  echo "==> Regenerating Xcode project (xcodegen generate)"
  (cd "${TARGET_DIR}" && xcodegen generate >/dev/null)
fi

if [[ -z "${BUILD_NUMBER}" ]]; then
  COUNTER_KEY="${BUNDLE_ID_OVERRIDE:-${SCHEME}}"
  BUILD_NUMBER="$(
    python3 - "${COUNTER_FILE}" "${COUNTER_KEY}" <<'PY'
import json, os, sys
path, key = sys.argv[1], sys.argv[2]
data = {}
if os.path.exists(path):
    try:
        with open(path) as f:
            data = json.load(f)
    except Exception:
        data = {}
default_floor = 19 if key in ("Termbridge", "com.termbridge.ios") else 0
print(int(data.get(key, default_floor)) + 1)
PY
  )"
fi

echo "==> Ad-Hoc OTA build: scheme=${SCHEME} build=${BUILD_NUMBER}"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/termbridge-ota.XXXXXX")"
cleanup() {
  if [[ "${KEEP_ARTIFACTS}" != "1" ]]; then
    rm -rf "${WORK_DIR}"
  else
    echo "==> Preserved build artifacts at ${WORK_DIR}"
  fi
}
trap cleanup EXIT

ARCHIVE_PATH="${WORK_DIR}/${SCHEME}.xcarchive"
EXPORT_DIR="${WORK_DIR}/export"
EXPORT_PLIST="${WORK_DIR}/ExportOptions.plist"
mkdir -p "${EXPORT_DIR}"

cat > "${EXPORT_PLIST}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key>
  <string>ad-hoc</string>
  <key>signingStyle</key>
  <string>automatic</string>
  <key>teamID</key>
  <string>${APPLE_TEAM_ID}</string>
  <key>compileBitcode</key>
  <false/>
  <key>stripSwiftSymbols</key>
  <true/>
  <key>thinning</key>
  <string>&lt;none&gt;</string>
</dict>
</plist>
EOF

AUTH_ARGS=()
if [[ -n "${ASC_KEY_ID:-}" && -n "${ASC_ISSUER_ID:-}" ]]; then
  ASC_KEY_PATH="${ASC_KEY_PATH:-${HOME}/.appstoreconnect/AuthKey_${ASC_KEY_ID}.p8}"
  if [[ -f "${ASC_KEY_PATH}" ]]; then
    AUTH_ARGS=(
      -allowProvisioningUpdates
      -authenticationKeyPath "${ASC_KEY_PATH}"
      -authenticationKeyID "${ASC_KEY_ID}"
      -authenticationKeyIssuerID "${ASC_ISSUER_ID}"
    )
  fi
fi

ARCHIVE_OVERRIDES=(DEVELOPMENT_TEAM="${APPLE_TEAM_ID}" CODE_SIGN_STYLE=Automatic CURRENT_PROJECT_VERSION="${BUILD_NUMBER}")
[[ -n "${MARKETING_VERSION}" ]] && ARCHIVE_OVERRIDES+=(MARKETING_VERSION="${MARKETING_VERSION}")
if [[ ${#EXTRA_BUILD_SETTINGS[@]} -gt 0 ]]; then
  ARCHIVE_OVERRIDES+=("${EXTRA_BUILD_SETTINGS[@]}")
fi

DERIVED_DATA_ARGS=()
if [[ "${USE_SHARED_DERIVED_DATA:-0}" != "1" ]]; then
  DERIVED_DATA_ARGS=(-derivedDataPath "${WORK_DIR}/DerivedData")
fi

echo "==> Archiving Release build..."
env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u all_proxy \
  xcodebuild \
  "${CONTAINER_ARGS[@]}" \
  -scheme "${SCHEME}" \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  "${DERIVED_DATA_ARGS[@]}" \
  -archivePath "${ARCHIVE_PATH}" \
  "${ARCHIVE_OVERRIDES[@]}" \
  "${AUTH_ARGS[@]}" \
  archive > "${WORK_DIR}/archive.log" 2>&1 || {
    echo "Archive failed (last 60 lines):" >&2
    tail -n 60 "${WORK_DIR}/archive.log" >&2
    exit 1
  }

echo "==> Exporting Ad-Hoc signed IPA..."
env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u ALL_PROXY -u all_proxy \
  xcodebuild -exportArchive \
  -archivePath "${ARCHIVE_PATH}" \
  -exportOptionsPlist "${EXPORT_PLIST}" \
  -exportPath "${EXPORT_DIR}" \
  "${AUTH_ARGS[@]}" \
  > "${WORK_DIR}/export.log" 2>&1 || {
    echo "Export failed (last 60 lines):" >&2
    tail -n 60 "${WORK_DIR}/export.log" >&2
    exit 1
  }

IPA_PATH="$(find "${EXPORT_DIR}" -maxdepth 1 -name '*.ipa' | head -n 1)"
[[ -n "${IPA_PATH}" && -f "${IPA_PATH}" ]] || { echo "Error: Exported .ipa not found in ${EXPORT_DIR}" >&2; exit 1; }

echo "==> Verifying Ad-Hoc signature & provisioned devices..."
INSPECT_DIR="${WORK_DIR}/inspect"
mkdir -p "${INSPECT_DIR}"
unzip -q "${IPA_PATH}" -d "${INSPECT_DIR}"
APP_BUNDLE="$(find "${INSPECT_DIR}/Payload" -maxdepth 1 -name '*.app' | head -n 1)"
[[ -d "${APP_BUNDLE}" ]] || { echo "Error: .app missing inside IPA" >&2; exit 1; }
codesign --verify --deep --strict "${APP_BUNDLE}"

INFO_PLIST="${APP_BUNDLE}/Info.plist"
BUNDLE_ID="${BUNDLE_ID_OVERRIDE:-$(plutil -extract CFBundleIdentifier raw "${INFO_PLIST}")}"
VERSION="$(plutil -extract CFBundleShortVersionString raw "${INFO_PLIST}")"
ACTUAL_BUILD="$(plutil -extract CFBundleVersion raw "${INFO_PLIST}")"
TITLE="${TITLE_OVERRIDE:-$(plutil -extract CFBundleDisplayName raw "${INFO_PLIST}" 2>/dev/null || plutil -extract CFBundleName raw "${INFO_PLIST}")}"
IPA_SIZE="$(stat -f%z "${IPA_PATH}")"
IPA_SHA256="$(shasum -a 256 "${IPA_PATH}" | awk '{print $1}')"

if [[ -f "${APP_BUNDLE}/embedded.mobileprovision" ]]; then
  DEVICE_COUNT="$(
    security cms -D -i "${APP_BUNDLE}/embedded.mobileprovision" 2>/dev/null \
      | python3 -c 'import plistlib, sys; d = plistlib.loads(sys.stdin.buffer.read()); print(len(d.get("ProvisionedDevices", [])))'
  )"
  echo "==> Verified Ad-Hoc IPA: ${TITLE} (${BUNDLE_ID}) v${VERSION} (${ACTUAL_BUILD}), ${IPA_SIZE} bytes, ${DEVICE_COUNT} provisioned devices"
else
  echo "Error: Missing embedded.mobileprovision in Ad-Hoc IPA" >&2
  exit 1
fi

if [[ "${DRY_RUN}" == "1" ]]; then
  echo "==> DRY_RUN=1 set; skipping OSS upload."
  exit 0
fi

R2_KEY="ota/${BUNDLE_ID}/${VERSION}-b${ACTUAL_BUILD}-${IPA_SHA256:0:12}.ipa"

echo "==> Uploading IPA to private Cloudflare R2 (${TB_OTA_R2_BUCKET}/${R2_KEY})..."
(
  cd "${REPO_ROOT}/cloudflare/downloads-site"
  npx wrangler r2 object put "${TB_OTA_R2_BUCKET}/${R2_KEY}" \
    --file "${IPA_PATH}" \
    --content-type "application/octet-stream" \
    --remote >/dev/null
)

RESULT_JSON="$(
  python3 - "${TB_OTA_BASE_URL}" "${TB_OTA_SIGNING_SECRET}" "${R2_KEY}" "${BUNDLE_ID}" "${VERSION}" "${ACTUAL_BUILD}" "${TITLE}" "${IPA_SIZE}" "${IPA_SHA256}" "${TTL_SECONDS}" "${NOTES}" "${COUNTER_FILE}" "${OTA_STATE_FILE}" "${SCHEME}" <<'PY'
import base64, hashlib, hmac, json, os, sys, time, urllib.parse

(
    base_url, secret, r2_key, bundle_id, version, build, title,
    size_s, sha256, ttl_s, notes, counter_file, state_file, scheme
) = sys.argv[1:]

base_url = base_url.rstrip("/")
now = int(time.time())
ttl = max(300, min(30 * 86400, int(ttl_s)))
exp = now + ttl
size = int(size_s)

payload = {
    "k": r2_key,
    "id": bundle_id,
    "v": version,
    "b": build,
    "t": title,
    "sz": size,
    "exp": exp,
}
if notes.strip():
    payload["notes"] = notes.strip()[:300]

raw_json = json.dumps(payload, separators=(",", ":"), ensure_ascii=False).encode("utf-8")
encoded_p = base64.urlsafe_b64encode(raw_json).decode("ascii").rstrip("=")
sig = hmac.new(secret.encode("utf-8"), encoded_p.encode("ascii"), hashlib.sha256).hexdigest()
qs = f"p={urllib.parse.quote(encoded_p, safe='')}&s={sig}"

install_url = f"{base_url}/ota/install?{qs}"
manifest_url = f"{base_url}/ota/manifest?{qs}"
ipa_url = f"{base_url}/ota/ipa?{qs}"
itms_url = f"itms-services://?action=download-manifest&url={urllib.parse.quote(manifest_url, safe='')}"

# Persist incremented build counter atomically
os.makedirs(os.path.dirname(counter_file), exist_ok=True)
counters = {}
if os.path.exists(counter_file):
    try:
        with open(counter_file) as f:
            counters = json.load(f)
    except Exception:
        counters = {}
try:
    b_int = int(build)
    counters[bundle_id] = max(int(counters.get(bundle_id, 0)), b_int)
    counters[scheme] = max(int(counters.get(scheme, 0)), b_int)
except ValueError:
    pass
tmp_c = f"{counter_file}.{os.getpid()}.tmp"
with open(tmp_c, "w") as f:
    json.dump(counters, f, indent=2)
    f.write("\n")
os.chmod(tmp_c, 0o600)
os.replace(tmp_c, counter_file)

# Persist latest OTA record for TermBridge Host & iOS in-app updater
record = {
    "bundleId": bundle_id,
    "title": title,
    "version": version,
    "build": build,
    "size": size,
    "sha256": sha256,
    "notes": notes.strip() if notes.strip() else None,
    "uploadedAt": now * 1000,
    "expiresAt": exp * 1000,
    "installUrl": install_url,
    "manifestUrl": manifest_url,
    "ipaUrl": ipa_url,
    "itmsUrl": itms_url,
}
state = {"apps": {}}
if os.path.exists(state_file):
    try:
        with open(state_file) as f:
            existing = json.load(f)
            if isinstance(existing, dict):
                state = existing
                state.setdefault("apps", {})
    except Exception:
        state = {"apps": {}}
state["apps"][bundle_id] = record
if bundle_id == "com.termbridge.ios":
    state["termbridge"] = record
tmp_s = f"{state_file}.{os.getpid()}.tmp"
with open(tmp_s, "w") as f:
    json.dump(state, f, ensure_ascii=False, indent=2)
    f.write("\n")
os.chmod(tmp_s, 0o600)
os.replace(tmp_s, state_file)

print(json.dumps(record, ensure_ascii=False, indent=2))
PY
)"

MANIFEST_URL="$(printf '%s' "${RESULT_JSON}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["manifestUrl"])')"
IPA_URL="$(printf '%s' "${RESULT_JSON}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["ipaUrl"])')"
INSTALL_URL="$(printf '%s' "${RESULT_JSON}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["installUrl"])')"

echo "==> Verifying live HTTPS OTA endpoints (HEAD manifest + HEAD ipa redirect)..."
curl -fsSI "${MANIFEST_URL}" >/dev/null
IPA_HEAD="$(curl -fsSI -L "${IPA_URL}")"
REMOTE_LEN="$(printf '%s' "${IPA_HEAD}" | awk -F': ' 'tolower($1)=="content-length"{gsub(/\r/,"",$2); val=$2} END{print val}')"
if [[ "${REMOTE_LEN}" != "${IPA_SIZE}" ]]; then
  echo "Error: Remote OSS IPA Content-Length (${REMOTE_LEN}) != local size (${IPA_SIZE})" >&2
  exit 1
fi

echo "==> OTA Ready & Verified (${IPA_SIZE} bytes)!"
echo "Install Page (Safari / WeChat): ${INSTALL_URL}"
printf '%s\n' "${RESULT_JSON}"
