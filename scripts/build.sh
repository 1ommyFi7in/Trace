#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mode=${1:-debug}
metadata=$(python3 scripts/package_release.py --metadata)
read -r version build_number <<< "$metadata"
architecture=$(uname -m)
case "$architecture" in
  arm64) go_arch=arm64 ;;
  x86_64) go_arch=amd64 ;;
  *) echo "Unsupported macOS architecture: $architecture" >&2; exit 2 ;;
esac
case "$mode" in
  debug) name="Trace Dev"; display_name="Orbit Dev"; bid=local.trace.dev; profile=dev; go_tags=tracedev ;;
  release) name=Trace; display_name=Orbit; bid=local.trace; profile=prod; go_tags= ;;
  smoke) name="Trace Smoke"; display_name="Orbit Smoke"; bid=local.trace.smoke; profile=test; go_tags=tracetest ;;
  *) exit 2 ;;
esac
export MACOSX_DEPLOYMENT_TARGET=14.0
root="$PWD/build/$mode"
bundle="$root/$name.app"
mkdir -p "$root"
stage=$(mktemp -d "$root/.stage.XXXXXX")
trap 'rm -rf "$stage"' EXIT
contents="$stage/$name.app/Contents"
mkdir -p "$contents"/{MacOS,Helpers,Resources}
# All configurations share the artwork. Regenerate it only when the source changes.
icon_source=scripts/draw_app_icon.swift
read -r icon_checksum icon_size < <(cksum < "$icon_source")
icon_cache="$PWD/build/icons/$icon_checksum-$icon_size"
if [[ ! -s "$icon_cache/Trace.icns" ]]; then
  mkdir -p "$icon_cache" "$stage/Trace.iconset"
  xcrun swift "$icon_source" "$stage/Trace.iconset"
  /usr/bin/iconutil -c icns "$stage/Trace.iconset" -o "$stage/Trace.icns"
  mv -f "$stage/Trace.icns" "$icon_cache/Trace.icns"
fi
install -m 644 "$icon_cache/Trace.icns" "$contents/Resources/Trace.icns"
python3 -B scripts/build_postgres.py "$contents/Resources/Postgres"
python3 scripts/package_release.py --install-kit "$contents/Resources/ImportKit"
go_args=(-tags "$go_tags" -mod=readonly -trimpath)
if [[ "$mode" == release ]]; then
  go_args+=(-buildvcs=false)
fi
(cd backend && CGO_ENABLED=0 GOOS=darwin GOARCH="$go_arch" go build "${go_args[@]}" -ldflags "-X main.profile=$profile -X main.build=$version" -o "$contents/Helpers/trace-core" ./cmd/trace-core)
swift_args=(--package-path macos -c "$mode")
if [[ "$mode" == smoke ]]; then
  swift_args=(--package-path macos --scratch-path "$root/swift" -c release -Xswiftc -DTRACE_RELEASE_SMOKE)
fi
# SwiftPM can stamp the deployment target as the SDK version. AppKit uses
# the linked SDK version to select its native appearance.
sdk_version=$(xcrun --sdk macosx --show-sdk-version)
swift_args+=(
  -Xlinker -platform_version -Xlinker macos
  -Xlinker "$MACOSX_DEPLOYMENT_TARGET" -Xlinker "$sdk_version"
)
xcrun swift build "${swift_args[@]}" --product Trace
bin=$(xcrun swift build "${swift_args[@]}" --show-bin-path)
install -m 755 "$bin/Trace" "$contents/MacOS/Trace"
if [[ "$mode" == release ]]; then
  xcrun strip -S "$contents/MacOS/Trace"
fi
cat > "$contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>$display_name</string>
<key>CFBundleDisplayName</key><string>$display_name</string>
<key>CFBundleIdentifier</key><string>$bid</string>
<key>CFBundleExecutable</key><string>Trace</string>
<key>CFBundleIconFile</key><string>Trace.icns</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>$build_number</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSCalendarsFullAccessUsageDescription</key><string>Чтобы показать события выбранного календаря и по вашему подтверждению переносить встречи между Orbit и Календарём Apple.</string>
<key>UTExportedTypeDeclarations</key>
<array><dict>
  <key>UTTypeIdentifier</key><string>local.trace.backup</string>
  <key>UTTypeDescription</key><string>Trace Backup</string>
  <key>UTTypeConformsTo</key><array><string>public.data</string></array>
  <key>UTTypeTagSpecification</key><dict>
    <key>public.filename-extension</key><array><string>tracebackup</string></array>
    <key>public.mime-type</key><string>application/vnd.trace.backup</string>
  </dict>
</dict></array>
</dict></plist>
PLIST
plutil -lint "$contents/Info.plist"
codesign --force --sign - "$contents/Helpers/trace-core"
codesign --force --sign - "$stage/$name.app"
codesign --verify --deep --strict "$stage/$name.app"
if [[ "$mode" == release ]]; then
  archive="Trace-$version-$architecture.zip"
  python3 scripts/package_release.py "$stage/$name.app" "$stage/$archive"
  mv "$stage/$archive" "$root/$archive"
  echo "$root/$archive"
fi
rm -rf "$bundle"
mv "$stage/$name.app" "$bundle"
echo "$bundle"
