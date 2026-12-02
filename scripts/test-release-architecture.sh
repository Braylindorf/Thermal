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

[[ "${failures}" == 0 ]]
