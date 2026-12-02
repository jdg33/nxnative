#!/bin/zsh
# Builds NX Launcher.app and installs it in ~/Applications (or the folder given as $1).
set -euo pipefail
here=${0:A:h}
repo=${here:h}
dest=${1:-$HOME/Applications}
build=$here/.build
app=$build/NX\ Launcher.app

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
swiftc -O -parse-as-library -target arm64-apple-macosx26.0 \
  -o "$app/Contents/MacOS/NXLauncher" "$here"/Sources/*.swift

cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>NX Launcher</string>
  <key>CFBundleDisplayName</key><string>NX Launcher</string>
  <key>CFBundleIdentifier</key><string>org.nxnative.launcher</string>
  <key>CFBundleExecutable</key><string>NXLauncher</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.games</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NXRepoPath</key><string>$repo</string>
</dict></plist>
EOF

codesign --force --sign - "$app"
mkdir -p "$dest"
rm -rf "$dest/NX Launcher.app"
cp -R "$app" "$dest/"
echo "Installed $dest/NX Launcher.app"
