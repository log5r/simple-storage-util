#!/bin/bash
set -euo pipefail

usage() {
  printf '使い方: %s [rebuild]\n' "${0##*/}"
  printf '  通常: 差分ビルドして起動\n'
  printf '  rebuild: clean・再ビルドして起動\n'
}

STORAGE_BUILD_ACTIONS=(build)
if [[ $# -gt 1 ]]; then
  usage >&2
  exit 1
fi
case "${1:-}" in
  '') ;;
  rebuild) STORAGE_BUILD_ACTIONS=(clean build) ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 1 ;;
esac

STORAGE_PROJECT_ROOT="$(cd -- "$(dirname -- "$0")" && pwd)"
STORAGE_DERIVED_DATA="$STORAGE_PROJECT_ROOT/build/DerivedData"
STORAGE_APP="$STORAGE_DERIVED_DATA/Build/Products/Debug/StorageScope.app"

xcodebuild \
  -project "$STORAGE_PROJECT_ROOT/SimpleStorageUtil.xcodeproj" \
  -scheme SimpleStorageUtil \
  -configuration Debug \
  -destination 'platform=macOS' \
  -derivedDataPath "$STORAGE_DERIVED_DATA" \
  CODE_SIGN_STYLE=Manual \
  CODE_SIGN_IDENTITY=- \
  DEVELOPMENT_TEAM= \
  PROVISIONING_PROFILE_SPECIFIER= \
  CODE_SIGNING_ALLOWED=YES \
  "${STORAGE_BUILD_ACTIONS[@]}"

open "$STORAGE_APP"
