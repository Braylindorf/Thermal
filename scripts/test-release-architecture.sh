#!/usr/bin/env bash
set -euo pipefail

temp="$(mktemp -d)"
trap 'rm -rf "${temp}"' EXIT
project="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
mkdir -p "${temp}/scripts" "${temp}/prebuilt"
cp "${project}/scripts/"{build-app,release}.sh "${temp}/scripts/"
cp -R "${project}/Support" "${temp}/"
cp "${project}/"{LICENSE,NOTICE} "${temp}/"

printf 'int main(void) { return 0; }\n' > "${temp}/main.c"
for arch in arm64 x86_64; do
    xcrun clang -arch "${arch}" -mmacosx-version-min=14.0 "${temp}/main.c" -o "${temp}/${arch}"
done

# Exercise the normal build entry point without building the full Swift package
# or ever running the real installer. Only a verified local build should call it.
mkdir "${temp}/bin"
export FIXTURE="${temp}"
export PATH="${temp}/bin:${PATH}"
export THERMAL_INSTALL_DIR="${temp}/Applications"
unset CI BINARIES_DIR APP_BINARY HELPER_BINARY
cat > "${temp}/bin/swift" <<'SH'
#!/bin/bash
if [[ "${*: -1}" == --show-bin-path ]]; then printf '%s\n' "${FIXTURE}/prebuilt"; fi
SH
cat > "${temp}/scripts/install-app.sh" <<'SH'
#!/bin/bash
set -eu
[[ "$*" == --update-existing ]]
codesign --verify --deep --strict "${FIXTURE}/build/Thermal.app"
echo update >> "${FIXTURE}/updates"
SH
chmod +x "${temp}/bin/swift" "${temp}/scripts/install-app.sh"
cp "${temp}/arm64" "${temp}/prebuilt/Thermal"
cp "${temp}/arm64" "${temp}/prebuilt/FanControlHelper"
builder="${temp}/scripts/build-app.sh"
"${builder}" > "${temp}/output" 2>&1 || { cat "${temp}/output"; exit 1; }
[[ "$(cat "${temp}/updates")" == update ]] || { echo 'FAIL local build did not request an update'; exit 1; }
printf 'PASS verified local build requests an update\n'
ditto "${temp}/build/Thermal.app" "${temp}/first.app"
"${builder}" >> "${temp}/output" 2>&1 || { cat "${temp}/output"; exit 1; }
diff -qr "${temp}/first.app" "${temp}/build/Thermal.app" || { echo 'FAIL unchanged rebuild differs'; exit 1; }
printf 'PASS unchanged builds produce identical bundles\n'
: > "${temp}/updates"
"${builder}" --no-install >> "${temp}/output" 2>&1
CI=true "${builder}" >> "${temp}/output" 2>&1
"${builder}" --output-dir "${temp}/custom" >> "${temp}/output" 2>&1
"${builder}" --from-binaries "${temp}/prebuilt" >> "${temp}/output" 2>&1

failures=0
fail() {
    cat "${temp}/output" >&2
    printf 'FAIL %s\n' "$*" >&2
    failures=$((failures + 1))
}

if /bin/bash "${temp}/scripts/build-app.sh" --output-dir "${temp}/mismatch" \
    --app-binary "${temp}/arm64" --helper-binary "${temp}/x86_64" > "${temp}/output" 2>&1 ||
    ! /usr/bin/grep -q 'architecture mismatch' "${temp}/output" || [[ -e "${temp}/mismatch/Thermal.app" ]]; then
    fail 'mismatched architectures must be refused before publishing a bundle'
else
    printf 'PASS mismatched architectures\n'
fi

case "$(uname -m)" in
    arm64) other_arch=x86_64 ;;
    x86_64) other_arch=arm64 ;;
    *) printf 'FAIL unsupported test host architecture\n' >&2; exit 1 ;;
esac
cp "${temp}/${other_arch}" "${temp}/prebuilt/Thermal"
cp "${temp}/${other_arch}" "${temp}/prebuilt/FanControlHelper"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "${temp}/Support/Info.plist")"
archive="Thermal-${version}-${other_arch}.zip"
if BINARIES_DIR="${temp}/prebuilt" SIGNING_IDENTITY= /bin/bash "${temp}/scripts/release.sh" > "${temp}/output" 2>&1 &&
    [[ -f "${temp}/build/${archive}" ]] &&
    (cd "${temp}/build" && shasum -a 256 -c "${archive}.sha256") >> "${temp}/output" 2>&1; then
    printf 'PASS non-native release archive and checksum\n'
else
    fail 'archive and checksum must be named for the bundled architecture'
fi

xcrun lipo -create "${temp}/arm64" "${temp}/x86_64" -output "${temp}/prebuilt/Thermal"
# Swap the two fat header entries while leaving their slice offsets and data intact.
/usr/bin/perl -0777 -pe '
    die "expected a two-architecture fat Mach-O" unless substr($_, 0, 8) eq pack("NN", 0xcafebabe, 2);
    substr($_, 8, 40) = substr($_, 28, 20) . substr($_, 8, 20);
' < "${temp}/prebuilt/Thermal" > "${temp}/prebuilt/FanControlHelper"
chmod +x "${temp}/prebuilt/FanControlHelper"
app_archs="$(xcrun lipo -archs "${temp}/prebuilt/Thermal")"
helper_archs="$(xcrun lipo -archs "${temp}/prebuilt/FanControlHelper")"
archive="Thermal-${version}-arm64-x86_64.zip"
if [[ "${app_archs}" != "${helper_archs}" ]] &&
    BINARIES_DIR="${temp}/prebuilt" SIGNING_IDENTITY= /bin/bash "${temp}/scripts/release.sh" > "${temp}/output" 2>&1 &&
    [[ -f "${temp}/build/${archive}" ]] &&
    (cd "${temp}/build" && shasum -a 256 -c "${archive}.sha256") >> "${temp}/output" 2>&1; then
    printf 'PASS differently ordered universal slices and checksum\n'
else
    fail 'matching universal architecture sets must be accepted regardless of order'
fi

if [[ -s "${temp}/updates" ]]; then
    fail 'only the normal local build may update the installed app'
else
    printf 'PASS build-only, CI, custom output, prebuilt and release builds skip installation\n'
fi
[[ "${failures}" == 0 ]]
