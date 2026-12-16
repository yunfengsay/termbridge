#!/usr/bin/env bash
set -euo pipefail

# Build, sign, verify, and upload a Release iOS IPA to TestFlight internal testing.
# Never submits for public App Store review and never stores credentials in the repo.
#
# Required settings (via environment or ~/.termbridge/testflight.env):
#   ASC_APP_ID      App Store Connect App ID (numeric)
#   APPLE_TEAM_ID   Apple Developer Team ID (10-char; auto-detected from Distribution cert if omitted)
#   ASC_KEY_ID      App Store Connect API Key ID (for xcodebuild provisioning updates)
#   ASC_ISSUER_ID   App Store Connect API Issuer ID
#   ASC_KEY_PATH    Path to AuthKey_<KEY_ID>.p8 (defaults to ~/.appstoreconnect/AuthKey_<ASC_KEY_ID>.p8)
#
# Optional overrides:
#   MARKETING_VERSION   Override CFBundleShortVersionString (defaults to ios/project.yml)
#   BUILD_NUMBER        Override CFBundleVersion (defaults to asc next-build-number)
#   TEST_NOTES          Optional "What to Test" notes for TestFlight
#   TEST_LOCALE         Locale for TEST_NOTES (default: zh-Hans)
#   SKIP_TESTS=1        Skip `swift test` before archiving
#   EXEMPT_ENCRYPTION=1 Mark uploaded build usesNonExemptEncryption=false for internal TestFlight
#   DRY_RUN=1           Archive, export, and validate IPA without uploading
#   KEEP_ARTIFACTS=1    Keep temporary archive/export directory after completion

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
LOCAL_ENV="${TESTFLIGHT_ENV_FILE:-${HOME}/.termbridge/testflight.env}"

if [[ -f "${LOCAL_ENV}" ]]; then
  # shellcheck disable=SC1090
  source "${LOCAL_ENV}"
fi

usage() {
  cat <<'EOF'
Usage: ios/scripts/upload-testflight.sh [options]

Options:
  --version <x.y.z>    Override MARKETING_VERSION
  --build <n>          Override CURRENT_PROJECT_VERSION (default: auto-increment via asc)
  --notes <text>       Optional TestFlight "What to Test" notes
  --locale <code>      Locale for --notes (default: zh-Hans)
  --skip-tests         Skip `swift test` before archiving
  --exempt-encryption  Set usesNonExemptEncryption=false after upload (internal testing)
  --dry-run            Build, sign, and verify IPA without uploading
  --keep-artifacts     Keep temporary archive/export directory
  -h, --help           Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) MARKETING_VERSION="${2:?missing value for --version}"; shift 2 ;;
    --build) BUILD_NUMBER="${2:?missing value for --build}"; shift 2 ;;
    --notes) TEST_NOTES="${2:?missing value for --notes}"; shift 2 ;;
    --locale) TEST_LOCALE="${2:?missing value for --locale}"; shift 2 ;;
    --skip-tests) SKIP_TESTS=1; shift ;;
    --exempt-encryption) EXEMPT_ENCRYPTION=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --keep-artifacts) KEEP_ARTIFACTS=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

ASC_BIN="${ASC_BIN:-$(command -v asc || true)}"
if [[ -z "${ASC_BIN}" && -x "${HOME}/.local/bin/asc" ]]; then
  ASC_BIN="${HOME}/.local/bin/asc"
fi
if [[ -z "${ASC_BIN}" || ! -x "${ASC_BIN}" ]]; then
  echo "Error: App Store Connect CLI 'asc' not found in PATH or ~/.local/bin/asc" >&2
  exit 1
fi

if [[ -z "${ASC_APP_ID:-}" ]]; then
  echo "Error: ASC_APP_ID is required (set in env or ${LOCAL_ENV})" >&2
  exit 1
fi

if [[ -z "${APPLE_TEAM_ID:-}" ]]; then
  APPLE_TEAM_ID="$(
    security find-identity -v -p codesigning 2>/dev/null \
      | sed -n 's/.*"Apple Distribution:.*(\([A-Z0-9]\{10\}\))".*/\1/p' \
      | head -n 1
  )"
fi
if [[ -z "${APPLE_TEAM_ID:-}" ]]; then
  echo "Error: APPLE_TEAM_ID is required (or install an Apple Distribution signing identity)" >&2
  exit 1
fi

if [[ -z "${ASC_KEY_ID:-}" || -z "${ASC_ISSUER_ID:-}" ]]; then
  echo "Error: ASC_KEY_ID and ASC_ISSUER_ID are required for xcodebuild provisioning updates" >&2
  exit 1
fi

ASC_KEY_PATH="${ASC_KEY_PATH:-${HOME}/.appstoreconnect/AuthKey_${ASC_KEY_ID}.p8}"
if [[ ! -f "${ASC_KEY_PATH}" ]]; then
  echo "Error: AuthKey .p8 file not found at ${ASC_KEY_PATH}" >&2
  exit 1
fi

if [[ -z "${MARKETING_VERSION:-}" ]]; then
  MARKETING_VERSION="$(
    sed -n 's/^[[:space:]]*MARKETING_VERSION:[[:space:]]*"\?\([^"]*\)"\?/\1/p' "${IOS_DIR}/project.yml" \
      | head -n 1
  )"
fi
MARKETING_VERSION="${MARKETING_VERSION:-0.1.0}"

if [[ -z "${BUILD_NUMBER:-}" ]]; then
  BUILD_NUMBER="$(
    "${ASC_BIN}" builds next-build-number --app "${ASC_APP_ID}" --platform IOS --output json \
      | python3 -c 'import sys, json; print(json.load(sys.stdin)["nextBuildNumber"])'
  )"
fi

echo "==> Termbridge iOS TestFlight release: v${MARKETING_VERSION} (build ${BUILD_NUMBER})"

cd "${IOS_DIR}"

if command -v xcodegen >/dev/null 2>&1; then
  echo "==> Regenerating Xcode project (xcodegen generate)"
  xcodegen generate >/dev/null
fi

if [[ "${SKIP_TESTS:-0}" != "1" ]]; then
  echo "==> Running Swift unit tests (swift test)"
  swift test
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/termbridge-testflight.XXXXXX")"
cleanup() {
  if [[ "${KEEP_ARTIFACTS:-0}" != "1" ]]; then
    rm -rf "${WORK_DIR}"
  else
    echo "==> Preserved build artifacts at ${WORK_DIR}"
  fi
}
trap cleanup EXIT

ARCHIVE_PATH="${WORK_DIR}/Termbridge.xcarchive"
EXPORT_DIR="${WORK_DIR}/export"
EXPORT_PLIST="${WORK_DIR}/ExportOptions.plist"
mkdir -p "${EXPORT_DIR}"

cat > "${EXPORT_PLIST}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>method</key>
  <string>app-store-connect</string>
  <key>destination</key>
  <string>export</string>
  <key>signingStyle</key>
  <string>automatic</string>
  <key>teamID</key>
  <string>${APPLE_TEAM_ID}</string>
  <key>stripSwiftSymbols</key>
  <true/>
  <key>uploadSymbols</key>
  <true/>
</dict>
</plist>
EOF

echo "==> Archiving Release build..."
xcodebuild \
  -project Termbridge.xcodeproj \
  -scheme Termbridge \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath "${ARCHIVE_PATH}" \
  DEVELOPMENT_TEAM="${APPLE_TEAM_ID}" \
  MARKETING_VERSION="${MARKETING_VERSION}" \
  CURRENT_PROJECT_VERSION="${BUILD_NUMBER}" \
  -allowProvisioningUpdates \
  -authenticationKeyPath "${ASC_KEY_PATH}" \
  -authenticationKeyID "${ASC_KEY_ID}" \
  -authenticationKeyIssuerID "${ASC_ISSUER_ID}" \
  archive > "${WORK_DIR}/archive.log" 2>&1 || {
    echo "Archive failed (last 60 lines):" >&2
    tail -n 60 "${WORK_DIR}/archive.log" >&2
    exit 1
  }

echo "==> Exporting app-store-connect signed IPA..."
xcodebuild -exportArchive \
  -archivePath "${ARCHIVE_PATH}" \
  -exportOptionsPlist "${EXPORT_PLIST}" \
  -exportPath "${EXPORT_DIR}" \
  -allowProvisioningUpdates \
  -authenticationKeyPath "${ASC_KEY_PATH}" \
  -authenticationKeyID "${ASC_KEY_ID}" \
  -authenticationKeyIssuerID "${ASC_ISSUER_ID}" \
  > "${WORK_DIR}/export.log" 2>&1 || {
    echo "Export failed (last 60 lines):" >&2
    tail -n 60 "${WORK_DIR}/export.log" >&2
    exit 1
  }

IPA_PATH="${EXPORT_DIR}/Termbridge.ipa"
if [[ ! -f "${IPA_PATH}" ]]; then
  echo "Error: Exported IPA not found at ${IPA_PATH}" >&2
  exit 1
fi

echo "==> Verifying signed IPA integrity..."
INSPECT_DIR="${WORK_DIR}/inspect"
mkdir -p "${INSPECT_DIR}"
unzip -q "${IPA_PATH}" -d "${INSPECT_DIR}"
APP_BUNDLE="${INSPECT_DIR}/Payload/Termbridge.app"
codesign --verify --deep --strict "${APP_BUNDLE}"
if [[ ! -f "${APP_BUNDLE}/Assets.car" ]]; then
  echo "Error: Missing Assets.car (AppIcon) in exported IPA" >&2
  exit 1
fi
if [[ ! -f "${APP_BUNDLE}/PrivacyInfo.xcprivacy" ]]; then
  echo "Error: Missing PrivacyInfo.xcprivacy in exported IPA" >&2
  exit 1
fi
echo "==> Verified $(basename "${IPA_PATH}") ($(du -h "${IPA_PATH}" | awk '{print $1}'))"

if [[ "${DRY_RUN:-0}" == "1" ]]; then
  echo "==> DRY_RUN=1 set; skipping upload to App Store Connect."
  exit 0
fi

UPLOAD_ARGS=(
  builds upload
  --app "${ASC_APP_ID}"
  --ipa "${IPA_PATH}"
  --wait
  --poll-interval 15s
  --output json
)
if [[ -n "${TEST_NOTES:-}" ]]; then
  UPLOAD_ARGS+=(--test-notes "${TEST_NOTES}" --locale "${TEST_LOCALE:-zh-Hans}")
fi

echo "==> Uploading IPA to App Store Connect (TestFlight internal testing only)..."
UPLOAD_JSON="$("${ASC_BIN}" "${UPLOAD_ARGS[@]}")"
echo "${UPLOAD_JSON}"
if [[ "${EXEMPT_ENCRYPTION:-0}" == "1" ]]; then
  BUILD_ID="$(
    printf '%s' "${UPLOAD_JSON}" \
      | python3 -c 'import sys, json; d = json.load(sys.stdin); print(d.get("buildId") or d.get("id") or d.get("data", {}).get("id") or "")'
  )"
  if [[ -n "${BUILD_ID}" ]]; then
    echo "==> Setting usesNonExemptEncryption=false on build ${BUILD_ID}..."
    "${ASC_BIN}" builds update --build-id "${BUILD_ID}" --uses-non-exempt-encryption=false --output json >/dev/null
  else
    echo "Warning: could not parse buildId from upload output; skipping encryption update." >&2
  fi
fi
echo "==> Upload processed and ready in TestFlight."
