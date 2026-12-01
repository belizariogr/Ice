#!/bin/bash
# Release pipeline in stages, each working on files in ./build so it can run
# on its own:
#
#   build      universal Release build, unsigned: build/Ice.app
#   sign       Developer ID signature (hardened runtime) on the app and on the
#              code embedded in Sparkle.framework, inside out
#   notarize   notarize, staple, Gatekeeper check, build/Ice-<version>.zip, SHA-256
#
#   scripts/release.sh                 every stage (same as `all`)
#   scripts/release.sh sign notarize   only these, in this order
#
# Credentials (from the environment, or ./.env, which Git ignores):
#   MACOS_P12_FILE or MACOS_P12_BASE64,   Developer ID .p12, imported into a
#   + MACOS_P12_PASSWORD                  temporary keychain (CI). Without it,
#                                         the login keychain is used (local).
#   MACOS_CODESIGN_IDENTITY               optional SHA-1 or name; default: the
#                                         only "Developer ID Application".
#   MACOS_TEAM_ID                         default 3Z7C3Q7NMT
#   MACOS_NOTARY_APPLE_ID + MACOS_NOTARY_PASSWORD (app-specific password), or
#   MACOS_NOTARY_PROFILE                  a `notarytool store-credentials` profile.
#   SKIP_NOTARIZE=1                       `all` stops after sign.
set -euo pipefail
cd "$(dirname "$0")/.."

if [[ -f .env ]]; then
  set -a
  # shellcheck source=/dev/null
  source .env
  set +a
fi

fail() { echo "release: $*" >&2; exit 1; }

ALL_STAGES=(build sign notarize)
stages=("$@")
if [[ ${#stages[@]} -eq 0 || "${stages[*]}" == "all" ]]; then
  stages=(build sign)
  [[ "${SKIP_NOTARIZE:-0}" == "1" ]] || stages+=(notarize)
fi
for stage in "${stages[@]}"; do
  [[ " ${ALL_STAGES[*]} " == *" $stage "* ]] || fail "unknown stage: $stage (stages: ${ALL_STAGES[*]})"
done
wants() { [[ " ${stages[*]} " == *" $1 "* ]]; }

TEAM_ID="${MACOS_TEAM_ID:-3Z7C3Q7NMT}"
[[ "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || fail "invalid MACOS_TEAM_ID"
APP="build/Ice.app"
ENTITLEMENTS="Ice/Ice.entitlements"
requirement="=anchor apple generic and certificate leaf[subject.OU] = \"$TEAM_ID\" and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"

tmp_dir=""
keychain=""
original_keychains=()
cleanup() {
  if [[ -n "$keychain" ]]; then
    security list-keychains -d user -s ${original_keychains[@]+"${original_keychains[@]}"} >/dev/null 2>&1 || true
    security delete-keychain "$keychain" >/dev/null 2>&1 || true
  fi
  [[ -z "$tmp_dir" ]] || rm -rf "$tmp_dir"
}
trap cleanup EXIT
tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/ice-release.XXXXXX")"

# Retry a flaky network call (Apple's notary and ticket services drop
# connections now and then).
retry() {
  local attempt
  for attempt in 1 2 3 4 5; do
    "$@" && return 0
    [[ "$attempt" == 5 ]] && return 1
    echo "release: retrying in $((attempt * 15))s: $*" >&2
    sleep $((attempt * 15))
  done
}

need_signed_app() {
  [[ -d "$APP" ]] || fail "$APP is missing"
  codesign --verify --deep --strict -R "$requirement" "$APP" || fail "$APP is not signed with a Developer ID of $TEAM_ID"
}

app_version() {
  plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist"
}

# --- Signing identity (temporary keychain for a .p12) ------------------------
sign_args=()
setup_signing() {
  local p12_file="${MACOS_P12_FILE:-}"
  if [[ -z "$p12_file" && -n "${MACOS_P12_BASE64:-}" ]]; then
    p12_file="$tmp_dir/certificate.p12"
    base64 --decode >"$p12_file" <<<"$MACOS_P12_BASE64" || fail "MACOS_P12_BASE64 is not valid base64"
  fi
  if [[ -n "$p12_file" ]]; then
    [[ -f "$p12_file" ]] || fail "certificate not found: $p12_file"
    [[ -n "${MACOS_P12_PASSWORD:-}" ]] || fail "MACOS_P12_PASSWORD is required with a .p12"
    keychain="$tmp_dir/signing.keychain-db"
    while IFS= read -r item; do
      [[ -z "$item" ]] || original_keychains+=("$item")
    done < <(security list-keychains -d user | sed -e 's/^ *"//' -e 's/"$//')
    local keychain_password
    keychain_password="$(openssl rand -base64 32)"
    security create-keychain -p "$keychain_password" "$keychain"
    security set-keychain-settings -lut 3600 "$keychain"
    security unlock-keychain -p "$keychain_password" "$keychain"
    security list-keychains -d user -s "$keychain" ${original_keychains[@]+"${original_keychains[@]}"}
    security import "$p12_file" -k "$keychain" -P "$MACOS_P12_PASSWORD" \
      -T /usr/bin/codesign -T /usr/bin/security >/dev/null || fail "could not open the .p12 (check MACOS_P12_PASSWORD)"
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$keychain_password" "$keychain" >/dev/null
  fi

  local identity="${MACOS_CODESIGN_IDENTITY:-}"
  if [[ -z "$identity" ]]; then
    local matches
    matches="$(security find-identity -v -p codesigning ${keychain:+"$keychain"} \
      | grep "Developer ID Application: .*($TEAM_ID)" | awk '{print $2}' | sort -u)"
    [[ -n "$matches" ]] || fail "no \"Developer ID Application\" identity for team $TEAM_ID"
    [[ "$(wc -l <<<"$matches" | tr -d ' ')" == "1" ]] || fail "several Developer ID identities; set MACOS_CODESIGN_IDENTITY"
    identity="$matches"
  fi
  sign_args=(--force --options runtime --timestamp --sign "$identity")
  [[ -z "$keychain" ]] || sign_args+=(--keychain "$keychain")
}

# --- Notary credentials (checked before the slow stages) ---------------------
notary_args=()
setup_notary() {
  if [[ -n "${MACOS_NOTARY_APPLE_ID:-}" && -n "${MACOS_NOTARY_PASSWORD:-}" ]]; then
    notary_args=(--apple-id "$MACOS_NOTARY_APPLE_ID" --password "$MACOS_NOTARY_PASSWORD" --team-id "$TEAM_ID")
  elif [[ -n "${MACOS_NOTARY_PROFILE:-}" ]]; then
    notary_args=(--keychain-profile "$MACOS_NOTARY_PROFILE")
  else
    fail "set MACOS_NOTARY_APPLE_ID + MACOS_NOTARY_PASSWORD, or MACOS_NOTARY_PROFILE (or SKIP_NOTARIZE=1)"
  fi
  retry xcrun notarytool history "${notary_args[@]}" --output-format json >/dev/null \
    || fail "notary credentials were rejected"
}

# --- Stages -------------------------------------------------------------------
stage_build() {
  local derived="build/DerivedData"
  rm -rf "$APP"
  xcodebuild \
    -project Ice.xcodeproj \
    -scheme Ice \
    -configuration Release \
    -derivedDataPath "$derived" \
    -destination "generic/platform=macOS" \
    ARCHS="arm64 x86_64" \
    ONLY_ACTIVE_ARCH=NO \
    CODE_SIGNING_ALLOWED=NO \
    build
  ditto "$derived/Build/Products/Release/Ice.app" "$APP"
  local archs
  archs="$(lipo -archs "$APP/Contents/MacOS/Ice")"
  [[ " $archs " == *" arm64 "* && " $archs " == *" x86_64 "* ]] || fail "binary is not universal ($archs)"
}

stage_sign() {
  [[ -d "$APP" ]] || fail "$APP is missing (run the build stage first)"

  # Sign inside out: the helpers embedded in Sparkle first, then the
  # framework, then the app with its entitlements.
  local sparkle="$APP/Contents/Frameworks/Sparkle.framework"
  if [[ -d "$sparkle" ]]; then
    local version_dir="$sparkle/Versions/B"
    local item
    for item in "$version_dir"/XPCServices/*.xpc "$version_dir/Autoupdate" "$version_dir/Updater.app"; do
      [[ -e "$item" ]] || continue
      codesign "${sign_args[@]}" --preserve-metadata=entitlements "$item"
    done
    codesign "${sign_args[@]}" "$sparkle"
  fi
  codesign "${sign_args[@]}" --entitlements "$ENTITLEMENTS" "$APP"
  codesign --verify --deep --strict --verbose=2 "$APP"
  need_signed_app
}

stage_notarize() {
  need_signed_app
  local version zip result status id
  version="$(app_version)"
  zip="build/Ice-$version.zip"

  # An already stapled app (a retried stage) only needs the checks.
  if ! xcrun stapler validate -q "$APP" >/dev/null 2>&1; then
    local upload="$tmp_dir/Ice-upload.zip"
    ditto -c -k --keepParent "$APP" "$upload"
    result="$tmp_dir/notary.json"
    xcrun notarytool submit "$upload" "${notary_args[@]}" --wait --timeout 30m --output-format json >"$result" || true
    status="$(plutil -extract status raw "$result" 2>/dev/null || echo unknown)"
    if [[ "$status" != "Accepted" ]]; then
      id="$(plutil -extract id raw "$result" 2>/dev/null || true)"
      [[ -z "$id" ]] || xcrun notarytool log "$id" "${notary_args[@]}" >&2 || true
      fail "notarization status: $status"
    fi
    retry xcrun stapler staple "$APP" || fail "stapler failed"
  fi
  retry xcrun stapler validate "$APP" || fail "stapled ticket does not validate"
  spctl --assess --type execute --verbose=2 "$APP" || fail "Gatekeeper rejected the app"

  rm -f build/Ice-*.zip
  ditto -c -k --keepParent "$APP" "$zip"
  shasum -a 256 "$zip"
}

# Setup in this order: the keychain, then the notary check, so a bad
# credential fails before the slow stages.
if wants sign; then setup_signing; fi
if wants notarize; then setup_notary; fi

for stage in "${stages[@]}"; do
  echo "release: == $stage =="
  "stage_${stage//-/_}"
done
echo "release: done (${stages[*]})"
