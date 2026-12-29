#!/usr/bin/env bash
# What somebody who installs the package gets: a brand-new app that follows
# the README, built against this checkout with the Flutter that is in PATH.
# Every complete code sample of the README and the skills is compiled in
# it, and the sample tests are run.
#
#   fresh_app.sh android
#   fresh_app.sh ios cocoapods|swiftpm
set -euo pipefail

platform="$1"
ios_packages="${2:-}"
repo="$(cd "$(dirname "$0")/../.." && pwd)"
app="${RUNNER_TEMP:-/tmp}/mesh_fresh_${platform}${ios_packages:+_$ios_packages}"

if [ "$platform" = ios ]; then
  # An older Flutter may not know the setting: then CocoaPods is all it has.
  if [ "$ios_packages" = swiftpm ]; then
    flutter config --enable-swift-package-manager
  else
    flutter config --no-enable-swift-package-manager || true
  fi
fi

rm -rf "$app"
flutter create --platforms=android,ios --project-name mesh_fresh "$app" >/dev/null
cd "$app"
flutter pub add flutter_mesh_network --path "$repo"

cp "$repo/example/lib/main.dart" lib/main.dart
rm -f test/widget_test.dart
python3 "$repo/.github/scripts/extract_samples.py" "$repo" .

# README, Android: the two steps.
gradle=android/app/build.gradle.kts
[ -f "$gradle" ] || gradle=android/app/build.gradle
sed -i.bak -E 's/minSdk(Version)?[ =]+flutter\.minSdkVersion/minSdk = 26/' "$gradle"
grep -q 'minSdk = 26' "$gradle"
manifest=android/app/src/main/AndroidManifest.xml
python3 - "$manifest" <<'PY'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
text = path.read_text(encoding="utf-8")
line = '<uses-permission android:name="android.permission.ACCESS_FINE_LOCATION" android:maxSdkVersion="30" />'
head, sep, tail = text.partition(">")  # the end of the <manifest ...> tag
path.write_text(f"{head}{sep}\n    {line}{tail}", encoding="utf-8")
PY
grep -q ACCESS_FINE_LOCATION "$manifest"

# Errors only: an app template's lints differ from one Flutter to the next.
flutter analyze --no-fatal-infos --no-fatal-warnings
flutter test

if [ "$platform" = android ]; then
  # Maven Central now and then answers 429 to a runner that fetches anew.
  for attempt in 1 2 3; do
    if flutter build apk --debug; then break; fi
    [ "$attempt" = 3 ] && exit 1
    sleep 60
  done
  # The plugin's own permissions reached the app's manifest.
  merged="$(find build/app/intermediates -name AndroidManifest.xml -path '*merged_manifest*' -print -quit)"
  grep -q 'android.permission.BLUETOOTH_ADVERTISE' "$merged"
else
  flutter build ios --release --no-codesign
  if [ "$ios_packages" = swiftpm ]; then
    # Built as a Swift package, not through CocoaPods.
    generated="$(find ios -name Package.swift -path '*FlutterGeneratedPluginSwiftPackage*' -print -quit)"
    grep -n 'flutter_mesh_network' "$generated"
    if [ -f ios/Podfile.lock ] && grep -q 'flutter_mesh_network' ios/Podfile.lock; then
      echo 'flutter_mesh_network still came through CocoaPods' >&2
      exit 1
    fi
  else
    grep -n 'flutter_mesh_network' ios/Podfile.lock
  fi
fi
echo "fresh app ($platform ${ios_packages}) on $(flutter --version 2>/dev/null | sed -n 1p): ok"
