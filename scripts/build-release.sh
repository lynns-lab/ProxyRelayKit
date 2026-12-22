#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: scripts/build-release.sh --version <tag> [--build-number <positive-integer>] [--dist-root <dir>] [--signing-identity <identity>]

Builds ProxyRelay.app for Apple silicon. Signing defaults to ad hoc (-).
Public Developer ID signing and notarization run separately in release.yml.
USAGE
}

version=""
build_number="1"
dist_root="dist"
signing_identity="${CODE_SIGN_IDENTITY:--}"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --version|--build-number|--dist-root|--signing-identity)
      if [[ $# -lt 2 || -z "$2" || "$2" == --* ]]; then
        echo "Missing value for $1." >&2
        exit 1
      fi
      case "$1" in
        --version) version="$2" ;;
        --build-number) build_number="$2" ;;
        --dist-root) dist_root="$2" ;;
        --signing-identity) signing_identity="$2" ;;
      esac
      shift 2
      ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done
if [[ ! "$version" =~ ^v([0-9]+[.][0-9]+[.][0-9]+)(-[0-9A-Za-z.-]+)?$ ]]; then
  echo "Release tag must look like v1.2.3 or v1.2.3-rc.1." >&2
  exit 1
fi
marketing_version="${BASH_REMATCH[1]}"
if [[ ! "$build_number" =~ ^[1-9][0-9]*$ ]]; then
  echo "--build-number must be a positive integer." >&2
  exit 1
fi
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ "$dist_root" != /* ]]; then dist_root="$repo_root/$dist_root"; fi
derived_data="$repo_root/.build/ProxyRelay"
mkdir -p "$dist_root"
staging="$(mktemp -d "$dist_root/.arm64.stage.XXXXXX")"
trap 'rm -rf "$staging"' EXIT
# Xcode can retain resources removed from a target in an existing app bundle.
# Recreate the bundle while keeping compiled dependencies in DerivedData.
rm -rf "$derived_data/Build/Products/Release/ProxyRelay.app"
xcodebuild \
  -quiet \
  -workspace "$repo_root/ProxyRelayKit.xcworkspace" \
  -scheme ProxyRelay \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -derivedDataPath "$derived_data" \
  ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=YES \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  MARKETING_VERSION="$marketing_version" \
  CURRENT_PROJECT_VERSION="$build_number" \
  build
app="$staging/ProxyRelay.app"
ditto "$derived_data/Build/Products/Release/ProxyRelay.app" "$app"
# CFBundleShortVersionString contains only the numeric part of a prerelease.
plutil -insert ProxyRelayReleaseVersion -string "${version#v}" "$app/Contents/Info.plist"
timestamp_option="--timestamp=none"
if [[ "$signing_identity" != - ]]; then timestamp_option="--timestamp"; fi
codesign --force --options runtime --sign "$signing_identity" "$timestamp_option" "$app"
codesign --verify --deep --strict "$app"
mkdir -p "$dist_root/arm64"
rm -rf "$dist_root/arm64/ProxyRelay.app"
mv "$app" "$dist_root/arm64/"
echo "Staged app: $dist_root/arm64/ProxyRelay.app"
