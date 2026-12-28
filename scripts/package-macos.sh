#!/usr/bin/env bash
# Build a release on this Mac: Kagami.app, self-contained (libvlc and the
# patched rclone inside), in target/dist/Kagami.dmg.
#
# Needs Apple Silicon with Xcode 27, Rust, git, and Go (at least the version
# in rclone's go.mod) for scripts/build-rclone.sh. The first run fetches
# libvlc from VideoLAN into vendor/vlc.
#
# Usage: package-macos.sh
set -euo pipefail
cd "$(dirname "$0")/.."

# Pull the official signed libvlc straight from VideoLAN: macOS ships libvlc
# only inside VLC.app, so fetch the pinned .dmg, verify its checksum, and
# extract just lib/ + plugins/ into vendor/vlc, where build.rs links against
# it and bundle-macos.sh vendors it into the .app.
if [[ ! -d vendor/vlc/lib ]]; then
    ver=3.0.23
    dmg="vlc-${ver}-arm64.dmg"
    sha=fc6fac08d87f538517d44aca0c5e7a244b67c8c4cb589bf478363a7315fd5e0d
    tmp="$(mktemp -d)"
    curl -fsSL -o "$tmp/$dmg" "https://get.videolan.org/vlc/${ver}/macosx/${dmg}"
    echo "${sha}  $tmp/${dmg}" | shasum -a 256 -c -
    hdiutil attach "$tmp/$dmg" -nobrowse -mountpoint "$tmp/VLC"
    mkdir -p vendor/vlc
    ditto "$tmp/VLC/VLC.app/Contents/MacOS/lib" vendor/vlc/lib
    ditto "$tmp/VLC/VLC.app/Contents/MacOS/plugins" vendor/vlc/plugins
    hdiutil detach "$tmp/VLC"
    rm -rf "$tmp"
    bash scripts/vlc-cache-gen.sh vendor/vlc
fi

cargo build --release
# Kagami ships its own rclone: upstream at a pinned release plus
# patches/rclone. The app falls back to a system rclone without it.
bash scripts/build-rclone.sh

dist=target/dist
rm -rf "$dist"
mkdir -p "$dist/dmg"
app="$dist/dmg/Kagami.app"
version=$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -n1)

mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp target/release/Kagami "$app/Contents/MacOS/"
cp target/rclone/rclone "$app/Contents/MacOS/"
codesign --force --sign - "$app/Contents/MacOS/rclone"

# Vendor libvlc + its plugins into the bundle so the .app is self-contained
# and needs nothing installed. Built-ins only.
bash scripts/bundle-macos.sh "$app/Contents/MacOS/Kagami" "$app/Contents/Frameworks" "$PWD/vendor/vlc"

# Build AppIcon.icns from the 1024px source.
iconset="$dist/AppIcon.iconset"
mkdir -p "$iconset"
for s in 16 32 128 256 512; do
    sips -z $s $s assets/icon.png --out "$iconset/icon_${s}x${s}.png" >/dev/null
    sips -z $((s * 2)) $((s * 2)) assets/icon.png --out "$iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Kagami</string>
  <key>CFBundleExecutable</key><string>Kagami</string>
  <key>CFBundleIdentifier</key><string>com.Kagami.Kagami</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>${version}</string>
  <key>LSMinimumSystemVersion</key><string>27.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key><string>Image</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array><string>public.image</string></array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>Movie</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array><string>public.movie</string></array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>Matroska Video</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>CFBundleTypeExtensions</key>
      <array><string>mkv</string></array>
    </dict>
  </array>
</dict></plist>
PLIST
codesign --force --sign - "$app" # ad-hoc sign (required on arm64)

ln -s /Applications "$dist/dmg/Applications"
diskutil image create from --format ULFO --volumeName Kagami "$dist/dmg" "$dist/Kagami.dmg"
echo "packaged $dist/Kagami.dmg"
