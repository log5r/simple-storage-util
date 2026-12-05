#!/bin/bash
set -euo pipefail

STORAGE_PROJECT_ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd)"
STORAGE_INSTALL_TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/StorageScope-install-tests.XXXXXX")"
trap 'rm -rf "$STORAGE_INSTALL_TEST_ROOT"' EXIT
mkdir -p "$STORAGE_INSTALL_TEST_ROOT/bin" "$STORAGE_INSTALL_TEST_ROOT/project/Test.xcodeproj"
cp "$STORAGE_PROJECT_ROOT/install.sh" "$STORAGE_INSTALL_TEST_ROOT/project/install.sh"

# Stop at the build invocation: these tests never install or register an app.
cat > "$STORAGE_INSTALL_TEST_ROOT/bin/xcodebuild" <<'MOCK'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >> "$STORAGE_INSTALL_TEST_CALLS"
scheme=""; action=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    -scheme) scheme="$2"; shift 2 ;;
    -list|-showBuildSettings|build) action="$1"; shift ;;
    *) shift ;;
  esac
done
application_settings() {
  cat <<JSON
{"target":"$1","buildSettings":{"PRODUCT_TYPE":"com.apple.product-type.application","WRAPPER_EXTENSION":"app","PLATFORM_NAME":"macosx","TARGET_BUILD_DIR":"/unused","FULL_PRODUCT_NAME":"$1.app"}}
JSON
}
case "$action" in
  -list)
    case "$STORAGE_INSTALL_TEST_CASE" in
      single) printf '%s\n' '{"project":{"schemes":["MainApp"]}}' ;;
      extension) printf '%s\n' '{"project":{"schemes":["MainApp","StorageWidgetExtension"]}}' ;;
      two_apps) printf '%s\n' '{"project":{"schemes":["MainApp","SecondApp","StorageWidgetExtension"]}}' ;;
      custom) printf '%s\n' '{"project":{"schemes":["ReleaseBuild","StorageWidgetExtension"]}}' ;;
      two_custom) printf '%s\n' '{"project":{"schemes":["ReleaseBuild","DebugBuild","StorageWidgetExtension"]}}' ;;
      *) exit 90 ;;
    esac
    ;;
  -showBuildSettings)
    printf '[\n'
    if [[ "$scheme" == StorageWidgetExtension ]]; then
      printf '%s\n' '{"target":"StorageWidgetExtension","buildSettings":{"PRODUCT_TYPE":"com.apple.product-type.app-extension","WRAPPER_EXTENSION":"appex","PLATFORM_NAME":"macosx"}},'
    fi
    if [[ "$scheme" == SecondApp ]]; then
      application_settings SecondApp
    else
      application_settings MainApp
    fi
    printf ']\n'
    ;;
  build) exit 73 ;;
  *) exit 91 ;;
esac
MOCK
chmod +x "$STORAGE_INSTALL_TEST_ROOT/bin/xcodebuild"

run_case() {
  local fixture="$1" expected_status="$2" expected_output="$3" status=0
  shift 3
  : > "$STORAGE_INSTALL_TEST_ROOT/calls"
  STORAGE_INSTALL_TEST_CASE="$fixture" \
  STORAGE_INSTALL_TEST_CALLS="$STORAGE_INSTALL_TEST_ROOT/calls" \
  PATH="$STORAGE_INSTALL_TEST_ROOT/bin:$PATH" \
    bash "$STORAGE_INSTALL_TEST_ROOT/project/install.sh" \
      --destination "$STORAGE_INSTALL_TEST_ROOT/destination" "$@" \
      > "$STORAGE_INSTALL_TEST_ROOT/output" 2>&1 || status=$?
  if [[ "$status" -ne "$expected_status" ||
        "$(cat "$STORAGE_INSTALL_TEST_ROOT/output")" != *"$expected_output"* ]]; then
    cat "$STORAGE_INSTALL_TEST_ROOT/output" >&2
    printf 'FAIL installer %s: exit %s, expected %s and %s\n' \
      "$fixture" "$status" "$expected_status" "$expected_output" >&2
    exit 1
  fi
  [[ ! -e "$STORAGE_INSTALL_TEST_ROOT/destination" ]] || {
    printf 'FAIL installer tests must not reach installation\n' >&2; exit 1;
  }
}

run_case single 73 'ビルド: MainApp / Release'
for fixture in extension custom two_apps two_custom; do
  run_case "$fixture" 1 '--schemeでmacOSアプリのスキームを指定してください'
done
printf 'PASS installer selects a single scheme and reports ambiguous schemes\n'

# Configure the disposable installer to exercise the default and its CLI override.
sed -i '' 's/^default_scheme=""$/default_scheme="MainApp"/' "$STORAGE_INSTALL_TEST_ROOT/project/install.sh"
run_case extension 73 'ビルド: MainApp / Release'
run_case two_apps 73 'ビルド: SecondApp / Debug' \
  --scheme SecondApp --app-target SecondApp --configuration Debug
[[ "$(cat "$STORAGE_INSTALL_TEST_ROOT/calls")" != *'-list'* ]] || {
  printf 'FAIL explicit scheme should bypass discovery\n' >&2; exit 1;
}
run_case extension 73 'ビルド: StorageWidgetExtension / Release' \
  --scheme StorageWidgetExtension --app-target MainApp
run_case single 1 'macOSアプリを1つに特定できません。' \
  --scheme MainApp --app-target MissingApp
printf 'PASS installer honors explicit scheme, app target, and configuration\n'

run_case single 73 'ビルド: MainApp / Release'
grep -q 'ENABLE_HARDENED_RUNTIME=NO' "$STORAGE_INSTALL_TEST_ROOT/calls"
run_case single 73 'ビルド: MainApp / Release' --project-signing
if grep -q 'ENABLE_HARDENED_RUNTIME=' "$STORAGE_INSTALL_TEST_ROOT/calls"; then
  printf 'FAIL project signing should preserve the project runtime setting\n' >&2; exit 1
fi
printf 'PASS installer overrides hardened runtime only for ad hoc signing\n'

/usr/bin/osascript -l JavaScript "$STORAGE_PROJECT_ROOT/Tests/InstallTerminationTests.js" \
  "$STORAGE_PROJECT_ROOT/install.sh"

# Exercise the real shell flow with a disposable bundle. BASH_ENV replaces only
# process termination and registration; no real application is launched or killed.
cat > "$STORAGE_INSTALL_TEST_ROOT/mock-env.sh" <<'MOCK'
function /usr/bin/osascript() {
  cat > /dev/null
  [[ "$4" == com.example.installer-test ]] || return 92
  printf 'terminate\n' >> "$STORAGE_INSTALL_TEST_CALLS"
  [[ "$STORAGE_INSTALL_TEST_CASE" != termination_failure ]] || return 1
  if [[ "$STORAGE_INSTALL_TEST_CASE" == not_running ]]; then
    printf 'not-running\n'
  else
    printf 'terminated\n'
  fi
}
function /usr/bin/ditto() {
  printf 'copy\n' >> "$STORAGE_INSTALL_TEST_CALLS"
  [[ "$STORAGE_INSTALL_TEST_CASE" != copy_failure ]] || return 1
  command /usr/bin/ditto "$@"
}
function /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister() {
  printf 'register\n' >> "$STORAGE_INSTALL_TEST_CALLS"
}
MOCK

source_app="$STORAGE_INSTALL_TEST_ROOT/source/Test App.app"
mkdir -p "$source_app/Contents/MacOS"
cat > "$source_app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.installer-test</string>
<key>CFBundleExecutable</key><string>TestApp</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
printf '#!/bin/sh\nexit 0\n' > "$source_app/Contents/MacOS/TestApp"
chmod +x "$source_app/Contents/MacOS/TestApp"
printf 'new\n' > "$source_app/Contents/version"

run_install_case() {
  local fixture="$1" expected_status="$2" expected_calls="$3" expected_version="$4"
  local status=0 destination="$STORAGE_INSTALL_TEST_ROOT/$1"
  local installed_app="$destination/Test App.app"
  mkdir -p "$destination"
  if [[ "$fixture" == symlink ]]; then
    ln -s "$source_app" "$installed_app"
  else
    /usr/bin/ditto "$source_app" "$installed_app"
    printf 'old\n' > "$installed_app/Contents/version"
    if [[ "$fixture" == wrong_bundle ]]; then
      /usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier com.example.other-app' \
        "$installed_app/Contents/Info.plist"
    fi
  fi
  : > "$STORAGE_INSTALL_TEST_ROOT/calls"
  STORAGE_INSTALL_TEST_CASE="$fixture" \
  STORAGE_INSTALL_TEST_CALLS="$STORAGE_INSTALL_TEST_ROOT/calls" \
  BASH_ENV="$STORAGE_INSTALL_TEST_ROOT/mock-env.sh" \
    /bin/bash "$STORAGE_INSTALL_TEST_ROOT/project/install.sh" \
      --app "$source_app" --destination "$destination" \
      > "$STORAGE_INSTALL_TEST_ROOT/output" 2>&1 || status=$?
  if [[ "$status" -ne "$expected_status" ||
        "$(cat "$STORAGE_INSTALL_TEST_ROOT/calls")" != "$expected_calls" ||
        "$(cat "$installed_app/Contents/version")" != "$expected_version" ]]; then
    cat "$STORAGE_INSTALL_TEST_ROOT/output" "$STORAGE_INSTALL_TEST_ROOT/calls" >&2
    printf 'FAIL installer %s: exit %s, expected %s; check call order and installed version\n' \
      "$fixture" "$status" "$expected_status" >&2
    exit 1
  fi
  if [[ "$fixture" == running ]]; then
    [[ "$(cat "$STORAGE_INSTALL_TEST_ROOT/output")" == *'起動中のアプリを強制終了しました'* ]]
  elif [[ "$fixture" == symlink ]]; then
    [[ -L "$installed_app" ]]
  fi
}

run_install_case not_running 0 $'copy\nterminate\nregister' new
run_install_case running 0 $'copy\nterminate\nregister' new
run_install_case termination_failure 1 $'copy\nterminate' old
run_install_case copy_failure 1 copy old
run_install_case wrong_bundle 1 '' old
run_install_case symlink 1 '' new
printf 'PASS installer terminates after staging, preserves the previous app on failure, and rejects unsafe destinations\n'
printf 'All installer tests passed.\n'
