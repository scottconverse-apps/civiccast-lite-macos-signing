#!/bin/bash
set -e -o pipefail
export LC_ALL=C

PKG_IDENTIFIER="org.civiccast.lab.station"

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

[[ "${EXPECTED_VERSION:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "invalid release version"
[[ "${EXPECTED_COMMIT:-}" =~ ^[0-9a-f]{40}$ ]] || fail "invalid source commit"
[ "${EXPECTED_REF:-}" = "refs/tags/v$EXPECTED_VERSION" ] || fail "invalid release ref"
EXPECTED_PKG_BASENAME="CivicCast-Lite-$EXPECTED_VERSION-arm64-${EXPECTED_COMMIT:0:9}.pkg"

check_provenance() {
  local f="${1:-$SOURCE_DIR/BUILD-PROVENANCE.txt}"
  [ -f "$f" ] || fail "missing BUILD-PROVENANCE.txt: $f"
  grep -Fxq "package_version: $EXPECTED_VERSION" "$f" || fail "BUILD-PROVENANCE package_version mismatch"
  grep -Fxq "source_commit: $EXPECTED_COMMIT" "$f" || fail "BUILD-PROVENANCE source_commit mismatch"
  grep -Fxq "source_ref: $EXPECTED_REF" "$f" || fail "BUILD-PROVENANCE source_ref mismatch"
}

is_macho_runtime() {
  local f="${1-}" magic
  local LC_ALL=C; export LC_ALL
  [ -n "$f" ] && [ -f "$f" ] || return 1
  magic=$(/usr/bin/od -An -tx1 -N4 -v "$f" 2>/dev/null | /usr/bin/tr -d '[:space:]')
  case "$magic" in
    feedface|cefaedfe|feedfacf|cffaedfe|cafebabe|bebafeca|cafebabf|bfbafeca) ;;
    *) return 1 ;;
  esac
  /usr/bin/otool -hv "$f" 2>/dev/null | /usr/bin/awk '$5 ~ /^(EXECUTE|DYLIB|BUNDLE)$/ { f=1 } END { exit f ? 0 : 1 }'
}

verify_package_info() {
  local f="$1"
  [ -f "$f" ] || fail "missing PackageInfo: $f"
  grep -Fq '<pkg-info' "$f" || fail "PackageInfo missing pkg-info"
  grep -Fq "identifier=\"$PKG_IDENTIFIER\"" "$f" || fail "PackageInfo identifier mismatch"
  grep -Fq "version=\"$EXPECTED_VERSION\"" "$f" || fail "PackageInfo version mismatch"
}

: "${RUNNER_TEMP:?RUNNER_TEMP is required}"
: "${MACOS_CERT_APP_P12_BASE64:?MACOS_CERT_APP_P12_BASE64 is required}"
: "${MACOS_CERT_INSTALLER_P12_BASE64:?MACOS_CERT_INSTALLER_P12_BASE64 is required}"
: "${MACOS_CERT_P12_PASSWORD:?MACOS_CERT_P12_PASSWORD is required}"
: "${APPLE_TEAM_ID:?APPLE_TEAM_ID is required}"
: "${APPLE_API_KEY_P8_BASE64:?APPLE_API_KEY_P8_BASE64 is required}"
: "${APPLE_API_KEY_ID:?APPLE_API_KEY_ID is required}"
: "${APPLE_API_ISSUER_ID:?APPLE_API_ISSUER_ID is required}"

UNSIGNED_PKG="${UNSIGNED_PKG:-$RUNNER_TEMP/unsigned/$EXPECTED_PKG_BASENAME}"
SIGNED_DIR="${SIGNED_DIR:-$RUNNER_TEMP/signed}"
SOURCE_DIR="${SOURCE_DIR:-source}"
SIGNED_PKG="$SIGNED_DIR/$EXPECTED_PKG_BASENAME"
APP_IDENTITY="Developer ID Application: SCOTT GREGORY CONVERSE (${APPLE_TEAM_ID})"
INSTALLER_IDENTITY="Developer ID Installer: SCOTT GREGORY CONVERSE (${APPLE_TEAM_ID})"

case "$SIGNED_DIR" in
  "$RUNNER_TEMP"/*) ;;
  *) fail "SIGNED_DIR must be under RUNNER_TEMP" ;;
esac

[ -f "$UNSIGNED_PKG" ] || fail "unsigned package not found: $UNSIGNED_PKG"
[ -d "$SOURCE_DIR/.git" ] || fail "source checkout missing"

SOURCE_HEAD="$(git -C "$SOURCE_DIR" rev-parse HEAD)"
[ "$SOURCE_HEAD" = "$EXPECTED_COMMIT" ] || fail "source HEAD mismatch"
SOURCE_TAG_COMMIT="$(git -C "$SOURCE_DIR" rev-parse "${EXPECTED_REF}^{commit}")"
[ "$SOURCE_TAG_COMMIT" = "$EXPECTED_COMMIT" ] || fail "source tag mismatch"

umask 077
WORK_DIR="$(mktemp -d "$RUNNER_TEMP/civiccast-sign.XXXXXX")"
ORIGINAL_SEARCH_LIST=()
SEARCH_LIST_CHANGED=0
KEYCHAIN=""

cleanup() {
  set +e
  if [ "$SEARCH_LIST_CHANGED" -eq 1 ]; then
    if [ "${#ORIGINAL_SEARCH_LIST[@]}" -gt 0 ]; then
      security list-keychains -d user -s "${ORIGINAL_SEARCH_LIST[@]}" >/dev/null 2>&1
    fi
  fi
  if [ -n "$KEYCHAIN" ] && [ -e "$KEYCHAIN" ]; then
    security delete-keychain "$KEYCHAIN" >/dev/null 2>&1
  fi
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

save_user_search_list() {
  local line
  while IFS= read -r line; do
    line="${line#"${line%%[![:space:]]*}"}"
    case "$line" in
      '"'*'"')
        line="${line#'"'}"; line="${line%'"'}"
        ;;
    esac
    if [ -n "$line" ]; then
      ORIGINAL_SEARCH_LIST+=("$line")
    fi
  done < <(security list-keychains -d user)
}

APP_P12="$WORK_DIR/app.p12"
INSTALLER_P12="$WORK_DIR/installer.p12"
API_KEY_P8="$WORK_DIR/AuthKey.p8"

printf '%s' "$MACOS_CERT_APP_P12_BASE64" | base64 -D > "$APP_P12"
printf '%s' "$MACOS_CERT_INSTALLER_P12_BASE64" | base64 -D > "$INSTALLER_P12"
printf '%s' "$APPLE_API_KEY_P8_BASE64" | base64 -D > "$API_KEY_P8"
chmod 600 "$APP_P12" "$INSTALLER_P12" "$API_KEY_P8"

KEYCHAIN_PASSWORD="$(openssl rand -hex 32)"
KEYCHAIN="$WORK_DIR/civiccast-signing-$(openssl rand -hex 8).keychain-db"
security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
security set-keychain-settings -lut 21600 "$KEYCHAIN"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
security import "$APP_P12" -k "$KEYCHAIN" -P "$MACOS_CERT_P12_PASSWORD" -T /usr/bin/codesign
security import "$INSTALLER_P12" -k "$KEYCHAIN" -P "$MACOS_CERT_P12_PASSWORD" -T /usr/bin/productsign
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN" >/dev/null
save_user_search_list
security list-keychains -d user -s "$KEYCHAIN" "${ORIGINAL_SEARCH_LIST[@]}" >/dev/null
SEARCH_LIST_CHANGED=1

security find-identity -v -p codesigning "$KEYCHAIN" | grep -F -- "$APP_IDENTITY" >/dev/null || fail "missing Developer ID Application identity"
security find-identity -v "$KEYCHAIN" | grep -F -- "$INSTALLER_IDENTITY" >/dev/null || fail "missing Developer ID Installer identity"

umask 022
EXPANDED="$WORK_DIR/expanded"
pkgutil --expand-full "$UNSIGNED_PKG" "$EXPANDED"
PAYLOAD_ROOT="$EXPANDED/Payload"
[ -d "$PAYLOAD_ROOT" ] || fail "expanded Payload root missing"
[ -f "$EXPANDED/PackageInfo" ] || fail "expanded PackageInfo missing"
[ ! -e "$EXPANDED/Distribution" ] || fail "unexpected Distribution in component package"

APP_DIR="$PAYLOAD_ROOT/Library/Application Support/CivicCast Lab/app"
[ -d "$APP_DIR" ] || fail "app directory missing"
[ -x "$APP_DIR/bin/stationd" ] || fail "stationd missing or not executable"
[ -x "$APP_DIR/bin/channel-worker" ] || fail "channel-worker missing or not executable"

if find "$PAYLOAD_ROOT" -type d -name '*.app' -print -quit | grep -q .; then
  fail "unexpected .app bundle in payload"
fi

verify_package_info "$EXPANDED/PackageInfo"
check_provenance "$APP_DIR/BUILD-PROVENANCE.txt"
[ -x "$APP_DIR/media/libexec/gstreamer-1.0/gst-plugin-scanner" ] || fail "GStreamer scanner missing"
ORIG_SCRIPTS="$EXPANDED/Scripts"
PRESERVED_SCRIPTS="$WORK_DIR/scripts"
mkdir -p "$PRESERVED_SCRIPTS"
for s in preinstall postinstall; do
  src="$SOURCE_DIR/installer/macos/scripts/$s"
  dst="$PRESERVED_SCRIPTS/$s"
  [ -f "$src" ] || fail "missing original tagged script: $src"
  cp -p "$src" "$dst"
  chmod 755 "$dst"
  if [ -f "$ORIG_SCRIPTS/$s" ]; then
    cmp -s "$src" "$ORIG_SCRIPTS/$s" || fail "extracted $s differs from original tagged script"
  fi
done

verify_common_signature() {
  local path="$1"
  local info
  codesign --verify --strict --verbose=2 "$path" >/dev/null 2>&1 || fail "codesign verify failed: $path"
  info="$(codesign -dv --verbose=4 "$path" 2>&1)"
  printf '%s' "$info" | grep -F -- "TeamIdentifier=$APPLE_TEAM_ID" >/dev/null || fail "missing team identifier: $path"
  printf '%s' "$info" | grep -F -- "Timestamp=" >/dev/null || fail "missing timestamp: $path"
}

verify_app_signature() {
  local path="$1"
  local info
  verify_common_signature "$path"
  info="$(codesign -dv --verbose=4 "$path" 2>&1)"
  printf '%s' "$info" | grep -F -- "Authority=$APP_IDENTITY" >/dev/null || fail "wrong application authority: $path"
}

SIGNED_MACHO_COUNT=0
while IFS= read -r -d '' file_path; do
  if is_macho_runtime "$file_path"; then
    codesign --force --options runtime --timestamp --sign "$APP_IDENTITY" --keychain "$KEYCHAIN" "$file_path"
    verify_common_signature "$file_path"
    SIGNED_MACHO_COUNT=$((SIGNED_MACHO_COUNT + 1))
  fi
done < <(find "$PAYLOAD_ROOT" -type f -print0)
[ "$SIGNED_MACHO_COUNT" -gt 0 ] || fail "no Mach-O files found to sign"

while IFS= read -r -d '' bundle_path; do
  codesign --force --options runtime --timestamp --sign "$APP_IDENTITY" --keychain "$KEYCHAIN" "$bundle_path"
  verify_common_signature "$bundle_path"
done < <(find "$PAYLOAD_ROOT" -depth -type d \( -name '*.framework' -o -name '*.bundle' -o -name '*.xpc' \) -print0)

verify_app_signature "$APP_DIR/bin/stationd"
verify_app_signature "$APP_DIR/bin/channel-worker"

PLUGIN_COUNT="$(find "$APP_DIR" -type f -print | grep -E 'gstreamer-1[.]0|libgst.*[.](so|dylib)$' | wc -l | tr -d ' ' || true)"
[ "$PLUGIN_COUNT" -gt 0 ] || fail "no packaged GStreamer plugins found"
DYLIB_COUNT="$(find "$APP_DIR" -type f -name '*.dylib' -print | wc -l | tr -d ' ')"
[ "$DYLIB_COUNT" -gt 0 ] || fail "no packaged dylibs found"

UNSIGNED_REPACKED="$WORK_DIR/repacked.pkg"
pkgbuild --root "$PAYLOAD_ROOT" --scripts "$PRESERVED_SCRIPTS" --ownership recommended --identifier "$PKG_IDENTIFIER" --version "$EXPECTED_VERSION" --install-location / "$UNSIGNED_REPACKED"

rm -rf "$SIGNED_DIR"
mkdir -p "$SIGNED_DIR"
if ! productsign --sign "$INSTALLER_IDENTITY" --keychain "$KEYCHAIN" "$UNSIGNED_REPACKED" "$SIGNED_PKG" > "$WORK_DIR/productsign.log" 2>&1; then
  cat "$WORK_DIR/productsign.log" >&2
  fail "productsign failed"
fi
[ -f "$SIGNED_PKG" ] || fail "signed package was not created"

SIGNED_EXPANDED="$WORK_DIR/signed-expanded"
pkgutil --expand-full "$SIGNED_PKG" "$SIGNED_EXPANDED"
[ -f "$SIGNED_EXPANDED/PackageInfo" ] || fail "signed PackageInfo missing"
grep -q 'identifier="'"$PKG_IDENTIFIER"'"' "$SIGNED_EXPANDED/PackageInfo" || fail "signed package identifier mismatch"
grep -q 'version="'"$EXPECTED_VERSION"'"' "$SIGNED_EXPANDED/PackageInfo" || fail "signed package version mismatch"

SIGNED_APP="$SIGNED_EXPANDED/Payload/Library/Application Support/CivicCast Lab/app"
[ -x "$SIGNED_APP/bin/stationd" ] || fail "signed stationd missing"
[ -x "$SIGNED_APP/bin/channel-worker" ] || fail "signed channel-worker missing"
check_provenance "$SIGNED_APP/BUILD-PROVENANCE.txt"
verify_app_signature "$SIGNED_APP/bin/stationd"
verify_app_signature "$SIGNED_APP/bin/channel-worker"
verify_app_signature "$SIGNED_APP/media/libexec/gstreamer-1.0/gst-plugin-scanner"
SIGNED_PLUGIN_COUNT="$(find "$SIGNED_APP" -type f -print | grep -E 'gstreamer-1[.]0|libgst.*[.](so|dylib)$' | wc -l | tr -d ' ' || true)"
[ "$SIGNED_PLUGIN_COUNT" -gt 0 ] || fail "signed package missing GStreamer plugins"
SIGNED_DYLIB_COUNT="$(find "$SIGNED_APP" -type f -name '*.dylib' -print | wc -l | tr -d ' ')"
[ "$SIGNED_DYLIB_COUNT" -gt 0 ] || fail "signed package missing dylibs"

for lib in libcairo-gobject.2.dylib libgobject-2.0.0.dylib libharfbuzz-gobject.0.dylib; do
  p="$SIGNED_APP/media/lib/$lib"
  [ -f "$p" ] || fail "packaged library missing: $lib"
  /usr/bin/codesign --verify --all-architectures --strict "$p" || fail "invalid packaged signature: $lib"
  verify_app_signature "$p"
done

creds=(--key "$API_KEY_P8" --key-id "$APPLE_API_KEY_ID" --issuer "$APPLE_API_ISSUER_ID")
submit_json=$(xcrun notarytool submit "$SIGNED_PKG" "${creds[@]}" --output-format json) || fail "notarytool submit failed"
submission_id=$(printf '%s' "$submit_json" | jq -er '.id | select(test("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"))') || fail "invalid submission id"
printf 'Submission ID: %s\n' "$submission_id"
wait_rc=0
wait_json=$(xcrun notarytool wait "$submission_id" "${creds[@]}" --timeout 120m --output-format json) || wait_rc=$?
status=$(printf '%s' "${wait_json:-}" | jq -r '.status // empty' 2>/dev/null || true)
if [ "$wait_rc" -ne 0 ] || [ -z "$status" ]; then
  info_json=$(xcrun notarytool info "$submission_id" "${creds[@]}" --output-format json) || fail "notarytool info failed for submission $submission_id"
  status=$(printf '%s' "$info_json" | jq -er '.status') || fail "missing status for submission $submission_id"
fi
if [ "$status" = "Accepted" ]; then
  printf 'Notarization status: Accepted\n'
elif [ "$status" = "Invalid" ] || [ "$status" = "Rejected" ]; then
  xcrun notarytool log "$submission_id" "${creds[@]}"
  fail "Notarization $status for submission $submission_id"
else
  fail "Notarization status $status for submission $submission_id"
fi

xcrun stapler staple "$SIGNED_PKG"
xcrun stapler validate "$SIGNED_PKG"

set +e
PKG_SIG_OUTPUT="$(pkgutil --check-signature "$SIGNED_PKG" 2>&1)"
PKG_SIG_RC=$?
set -e
[ "$PKG_SIG_RC" -eq 0 ] || fail "pkgutil --check-signature failed"
printf '%s' "$PKG_SIG_OUTPUT" | grep -F -- "$INSTALLER_IDENTITY" >/dev/null || fail "package signature missing expected Installer identity"

set +e
SPCTL_OUTPUT="$(spctl -a -vvv -t install "$SIGNED_PKG" 2>&1)"
SPCTL_RC=$?
set -e
[ "$SPCTL_RC" -eq 0 ] || fail "spctl install assessment failed"
printf '%s' "$SPCTL_OUTPUT" | grep -F -- "source=Notarized Developer ID" >/dev/null || fail "spctl source is not Notarized Developer ID"

printf 'PKG_SIG_OUTPUT=%s\nSPCTL_OUTPUT=%s\nSIGNED_MACHO_COUNT=%s\n' "$PKG_SIG_OUTPUT" "$SPCTL_OUTPUT" "$SIGNED_MACHO_COUNT"

( cd "$SIGNED_DIR" && shasum -a 256 "$EXPECTED_PKG_BASENAME" ) | tee "$SIGNED_DIR/SHA256SUMS.txt"
