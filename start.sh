#!/bin/bash
set -euo pipefail

usage() {
  printf '使い方: %s [rebuild]\n' "${0##*/}"
  printf '  通常: 差分ビルドして起動\n'
  printf '  rebuild: clean・再ビルドし、~/Applicationsへ配置して起動\n'
}

STORAGE_BUILD_ACTIONS=(build)
STORAGE_INSTALL=false
if [[ $# -gt 1 ]]; then
  usage >&2
  exit 1
fi
case "${1:-}" in
  '') ;;
  rebuild) STORAGE_BUILD_ACTIONS=(clean build); STORAGE_INSTALL=true ;;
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

if [[ "$STORAGE_INSTALL" == true ]]; then
  # install.sh force-quits the running app before replacing it, so launch only after
  # the copy, and launch the installed copy so a single bundle stays registered.
  STORAGE_INSTALL_DESTINATION="${STORAGE_INSTALL_DESTINATION:-$HOME/Applications}"
  bash "$STORAGE_PROJECT_ROOT/install.sh" --app "$STORAGE_APP" \
    --destination "$STORAGE_INSTALL_DESTINATION"
  STORAGE_APP="$(cd -- "$STORAGE_INSTALL_DESTINATION" && pwd -P)/$(basename -- "$STORAGE_APP")"
fi

open "$STORAGE_APP"
