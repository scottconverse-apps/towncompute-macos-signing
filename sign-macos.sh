#!/bin/bash
# Sign, notarize and staple the unsigned TownCompute .pkg built from a tag.
# Called by .github/workflows/macos-sign.yml with the signing secrets in env.
#
#   TAG=v0.1.0 VERSION=0.1.0 UNSIGNED_PKG=.../TownCompute-0.1.0-arm64.pkg \
#   SOURCE_DIR=source SIGNED_DIR=.../signed \
#   MACOS_CERT_APP_P12_BASE64=... MACOS_CERT_INSTALLER_P12_BASE64=... \
#   MACOS_CERT_P12_PASSWORD=... APPLE_TEAM_ID=... \
#   APPLE_API_KEY_P8_BASE64=... APPLE_API_KEY_ID=... APPLE_API_ISSUER_ID=... \
#   bash sign-macos.sh
#
# No entitlements are applied: llama.cpp with Metal and the Rust binaries need
# none. Never prints a secret value.

set -e -o pipefail
export LC_ALL=C

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

for name in TAG VERSION RUNNER_TEMP \
  MACOS_CERT_APP_P12_BASE64 MACOS_CERT_INSTALLER_P12_BASE64 \
  MACOS_CERT_P12_PASSWORD APPLE_TEAM_ID \
  APPLE_API_KEY_P8_BASE64 APPLE_API_KEY_ID APPLE_API_ISSUER_ID; do
  value="${!name:-}"
  if [ -z "$value" ]; then
    fail "$name is empty; add it as an organization secret visible to this public repo"
  fi
done

case "$TAG" in
  v[0-9]*) ;;
  *) fail "TAG must start with v (got: $TAG)" ;;
esac
[ "${TAG#v}" = "$VERSION" ] || fail "VERSION ($VERSION) does not match TAG ($TAG)"

EXPECTED_VERSION="$VERSION"
EXPECTED_REF="refs/tags/$TAG"
EXPECTED_PKG_BASENAME="TownCompute-$VERSION-arm64.pkg"
PKG_IDENTIFIER="org.towncompute.hub"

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
if git -C "$SOURCE_DIR" rev-parse -q --verify "${EXPECTED_REF}^{commit}" >/dev/null; then
  TAG_COMMIT="$(git -C "$SOURCE_DIR" rev-parse "${EXPECTED_REF}^{commit}")"
  [ "$TAG_COMMIT" = "$SOURCE_HEAD" ] || fail "source HEAD is $SOURCE_HEAD, tag $TAG is $TAG_COMMIT"
fi

umask 077
WORK_DIR="$(mktemp -d "$RUNNER_TEMP/towncompute-sign.XXXXXX")"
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

check_provenance() {
  local f="${1:-}"
  [ -n "$f" ] && [ -f "$f" ] || fail "missing BUILD-PROVENANCE.txt: $f"
  grep -Fxq "package_version: $EXPECTED_VERSION" "$f" || fail "BUILD-PROVENANCE package_version mismatch"
  grep -Fxq "source_commit: $SOURCE_HEAD" "$f" || fail "BUILD-PROVENANCE source_commit mismatch"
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

# A. Temporary keychain with both Developer ID identities.
APP_P12="$WORK_DIR/app.p12"
INSTALLER_P12="$WORK_DIR/installer.p12"
API_KEY_P8="$WORK_DIR/AuthKey.p8"

printf '%s' "$MACOS_CERT_APP_P12_BASE64" | base64 -D > "$APP_P12"
printf '%s' "$MACOS_CERT_INSTALLER_P12_BASE64" | base64 -D > "$INSTALLER_P12"
printf '%s' "$APPLE_API_KEY_P8_BASE64" | base64 -D > "$API_KEY_P8"
chmod 600 "$APP_P12" "$INSTALLER_P12" "$API_KEY_P8"

KEYCHAIN_PASSWORD="$(openssl rand -hex 32)"
KEYCHAIN="$WORK_DIR/towncompute-signing-$(openssl rand -hex 8).keychain-db"
security create-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
security set-keychain-settings -lut 21600 "$KEYCHAIN"
security unlock-keychain -p "$KEYCHAIN_PASSWORD" "$KEYCHAIN"
security import "$APP_P12" -k "$KEYCHAIN" -P "$MACOS_CERT_P12_PASSWORD" \
  -T /usr/bin/codesign -T /usr/bin/productsign -T /usr/bin/productbuild
security import "$INSTALLER_P12" -k "$KEYCHAIN" -P "$MACOS_CERT_P12_PASSWORD" \
  -T /usr/bin/codesign -T /usr/bin/productsign -T /usr/bin/productbuild
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KEYCHAIN_PASSWORD" "$KEYCHAIN" >/dev/null
save_user_search_list
security list-keychains -d user -s "$KEYCHAIN" "${ORIGINAL_SEARCH_LIST[@]}" >/dev/null
SEARCH_LIST_CHANGED=1

security find-identity -v -p codesigning "$KEYCHAIN" | grep -F -- "$APP_IDENTITY" >/dev/null || fail "missing Developer ID Application identity"
security find-identity -v "$KEYCHAIN" | grep -F -- "$INSTALLER_IDENTITY" >/dev/null || fail "missing Developer ID Installer identity"

# C. Expand the unsigned package and locate its component payload.
umask 022
EXPANDED="$WORK_DIR/expanded"
pkgutil --expand-full "$UNSIGNED_PKG" "$EXPANDED"
COMPONENT=""
if [ -f "$EXPANDED/PackageInfo" ] && [ -d "$EXPANDED/Payload" ]; then
  COMPONENT="$EXPANDED"
else
  # productbuild puts the component at the top level (e.g. towncompute-component.pkg/);
  # some product archives use Packages/. Look in both.
  for d in "$EXPANDED"/*.pkg "$EXPANDED"/Packages/*.pkg; do
    [ -d "$d/Payload" ] || continue
    [ -z "$COMPONENT" ] || fail "more than one component package in $UNSIGNED_PKG"
    COMPONENT="$d"
  done
fi
[ -n "$COMPONENT" ] || fail "no component package with a Payload in $UNSIGNED_PKG"
PAYLOAD_ROOT="$COMPONENT/Payload"
[ -d "$PAYLOAD_ROOT" ] || fail "expanded Payload root missing"

INSTALL_ROOT="$PAYLOAD_ROOT/usr/local/towncompute"
[ -x "$INSTALL_ROOT/service/towncompute-service" ] || fail "towncompute-service missing or not executable"
[ -x "$INSTALL_ROOT/lucid/lucidd" ] || fail "lucidd missing or not executable"
[ -x "$INSTALL_ROOT/lucid/runtime/llama-server" ] || fail "llama-server missing or not executable"
[ -f "$INSTALL_ROOT/dashboard/index.html" ] || fail "dashboard index.html missing"
[ -x "$INSTALL_ROOT/bin/towncompute-configure" ] || fail "towncompute-configure missing or not executable"
[ -x "$INSTALL_ROOT/uninstall.sh" ] || fail "uninstall.sh missing or not executable"

verify_package_info "$COMPONENT/PackageInfo"
check_provenance "$INSTALL_ROOT/BUILD-PROVENANCE.txt"

ORIG_SCRIPTS="$COMPONENT/Scripts"
PRESERVED_SCRIPTS="$WORK_DIR/scripts"
mkdir -p "$PRESERVED_SCRIPTS"
for src in "$SOURCE_DIR"/deploy/macos/scripts/*; do
  [ -f "$src" ] || continue
  s="$(basename "$src")"
  dst="$PRESERVED_SCRIPTS/$s"
  cp -p "$src" "$dst"
  chmod 755 "$dst"
  if [ -f "$ORIG_SCRIPTS/$s" ]; then
    cmp -s "$src" "$ORIG_SCRIPTS/$s" || fail "extracted $s differs from original tagged script"
  fi
done

# D. Sign every Mach-O file, then bundles deepest first, then any .app last.
# No entitlements: llama.cpp with Metal and the Rust binaries need none.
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

while IFS= read -r -d '' app_path; do
  codesign --force --options runtime --timestamp --sign "$APP_IDENTITY" --keychain "$KEYCHAIN" "$app_path"
  verify_common_signature "$app_path"
done < <(find "$PAYLOAD_ROOT" -depth -type d -name '*.app' -print0)

verify_app_signature "$INSTALL_ROOT/service/towncompute-service"
verify_app_signature "$INSTALL_ROOT/lucid/lucidd"
verify_app_signature "$INSTALL_ROOT/lucid/runtime/llama-server"

# E. Pre-notarization gate: every Mach-O in the payload must be signed properly.
GATE_MACHO_COUNT=0
GATE_FAILURES=()
while IFS= read -r -d '' file_path; do
  is_macho_runtime "$file_path" || continue
  GATE_MACHO_COUNT=$((GATE_MACHO_COUNT + 1))
  if ! codesign --verify --strict "$file_path" >/dev/null 2>&1; then
    GATE_FAILURES+=("$file_path: codesign --verify --strict failed")
    continue
  fi
  info="$(codesign -dv --verbose=4 "$file_path" 2>&1)"
  printf '%s' "$info" | grep -F -- "Authority=$APP_IDENTITY" >/dev/null \
    || GATE_FAILURES+=("$file_path: missing Authority=$APP_IDENTITY")
  printf '%s' "$info" | grep -F -- "TeamIdentifier=$APPLE_TEAM_ID" >/dev/null \
    || GATE_FAILURES+=("$file_path: missing TeamIdentifier=$APPLE_TEAM_ID")
  printf '%s' "$info" | grep -F -- "Timestamp=" >/dev/null \
    || GATE_FAILURES+=("$file_path: missing Timestamp=")
done < <(find "$PAYLOAD_ROOT" -type f -print0)
[ "$GATE_MACHO_COUNT" -gt 0 ] || fail "gate: no Mach-O files found in the payload"
if [ "${#GATE_FAILURES[@]}" -gt 0 ]; then
  echo "GATE FAILED: $GATE_MACHO_COUNT Mach-O files checked, ${#GATE_FAILURES[@]} problems:" >&2
  printf '  %s\n' "${GATE_FAILURES[@]}" >&2
  fail "pre-notarization gate failed"
fi
echo "GATE_MACHO_COUNT=$GATE_MACHO_COUNT"

# F. Rebuild the component package, then sign it with the Installer identity.
UNSIGNED_REPACKED="$WORK_DIR/TownCompute-$VERSION-arm64-repacked.pkg"
pkgbuild --root "$PAYLOAD_ROOT" --scripts "$PRESERVED_SCRIPTS" --ownership recommended \
  --identifier "$PKG_IDENTIFIER" --version "$EXPECTED_VERSION" --install-location / "$UNSIGNED_REPACKED"

rm -rf "$SIGNED_DIR"
mkdir -p "$SIGNED_DIR"
if ! productsign --sign "$INSTALLER_IDENTITY" --keychain "$KEYCHAIN" "$UNSIGNED_REPACKED" "$SIGNED_PKG" > "$WORK_DIR/productsign.log" 2>&1; then
  cat "$WORK_DIR/productsign.log" >&2
  fail "productsign failed"
fi
[ -f "$SIGNED_PKG" ] || fail "signed package was not created"

# Check the signed package's payload matches the original product.
SIGNED_EXPANDED="$WORK_DIR/signed-expanded"
pkgutil --expand-full "$SIGNED_PKG" "$SIGNED_EXPANDED"
[ -f "$SIGNED_EXPANDED/PackageInfo" ] || fail "signed PackageInfo missing"
verify_package_info "$SIGNED_EXPANDED/PackageInfo"
SIGNED_ROOT="$SIGNED_EXPANDED/Payload/usr/local/towncompute"
[ -x "$SIGNED_ROOT/service/towncompute-service" ] || fail "signed towncompute-service missing"
[ -x "$SIGNED_ROOT/lucid/lucidd" ] || fail "signed lucidd missing"
[ -x "$SIGNED_ROOT/lucid/runtime/llama-server" ] || fail "signed llama-server missing"
check_provenance "$SIGNED_ROOT/BUILD-PROVENANCE.txt"
verify_app_signature "$SIGNED_ROOT/service/towncompute-service"
verify_app_signature "$SIGNED_ROOT/lucid/lucidd"
verify_app_signature "$SIGNED_ROOT/lucid/runtime/llama-server"

# G. Notarize.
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

# H. Staple.
xcrun stapler staple "$SIGNED_PKG"
xcrun stapler validate "$SIGNED_PKG"

# I. Package signature and Gatekeeper assessment.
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

printf '%s\n' "$PKG_SIG_OUTPUT"
printf '%s\n' "$SPCTL_OUTPUT"
printf 'SIGNED_MACHO_COUNT=%s\n' "$SIGNED_MACHO_COUNT"

# J. Checksums next to the package.
( cd "$SIGNED_DIR" && shasum -a 256 "$EXPECTED_PKG_BASENAME" ) | tee "$SIGNED_DIR/SHA256SUMS.txt"
