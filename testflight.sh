#!/bin/sh
# Archives Porthole for Vision Pro and iPhone and uploads both to TestFlight.
# Nothing is uploaded unless both build, so the two devices always get the same version.
# Needs an App Store Connect API key in ~/.appstoreconnect: private_keys/AuthKey_<id>.p8 and issuer_id.
# Raise CURRENT_PROJECT_VERSION in project.yml before each new upload.
set -eu
: "${DEVELOPMENT_TEAM:?Set DEVELOPMENT_TEAM locally for signing}"
cd "$(dirname "$0")"
out=${BUILD:-$PWD/build}
mkdir -p "$out"
key=$(ls "$HOME"/.appstoreconnect/private_keys/AuthKey_*.p8 | head -1)
id=$(basename "$key" .p8 | sed 's/AuthKey_//')
issuer=$(tr -d '[:space:]' < "$HOME/.appstoreconnect/issuer_id")
set -- "DEVELOPMENT_TEAM=$DEVELOPMENT_TEAM" -allowProvisioningUpdates -authenticationKeyPath "$key" -authenticationKeyID "$id" -authenticationKeyIssuerID "$issuer"
xcodegen generate
for platform in visionOS iOS; do
  xcodebuild -quiet -scheme Porthole -configuration Release -destination "generic/platform=$platform" \
    -archivePath "$out/Porthole-$platform.xcarchive" -derivedDataPath "$out/dd-porthole-release" "$@" archive
  echo "Archived for $platform."
done
cat > "$out/PortholeExportOptions.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>method</key><string>app-store-connect</string>
	<key>destination</key><string>upload</string>
	<key>signingStyle</key><string>automatic</string>
</dict>
</plist>
PLIST
for platform in visionOS iOS; do
  xcodebuild -exportArchive -archivePath "$out/Porthole-$platform.xcarchive" -exportOptionsPlist "$out/PortholeExportOptions.plist" \
    -exportPath "$out/export-porthole-$platform" "$@"
  echo "Uploaded for $platform."
done
