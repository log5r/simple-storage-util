#!/bin/bash
set -euo pipefail

STORAGE_PROJECT_ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd)"
STORAGE_START_TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/StorageScope-start-tests.XXXXXX")"
STORAGE_START_TEST_ROOT="$(cd -- "$STORAGE_START_TEST_ROOT" && pwd -P)"
trap 'rm -rf "$STORAGE_START_TEST_ROOT"' EXIT
mkdir -p "$STORAGE_START_TEST_ROOT/bin" "$STORAGE_START_TEST_ROOT/project"
cp "$STORAGE_PROJECT_ROOT/start.sh" "$STORAGE_START_TEST_ROOT/project/start.sh"

# Record every step instead of building, installing, or launching a real app.
cat > "$STORAGE_START_TEST_ROOT/bin/xcodebuild" <<'MOCK'
#!/bin/bash
printf 'xcodebuild %s\n' "${*: -2}" >> "$STORAGE_START_TEST_CALLS"
[[ "$STORAGE_START_TEST_CASE" != build_failure ]] || exit 65
MOCK
cat > "$STORAGE_START_TEST_ROOT/bin/open" <<'MOCK'
#!/bin/bash
printf 'open %s\n' "$*" >> "$STORAGE_START_TEST_CALLS"
MOCK
cat > "$STORAGE_START_TEST_ROOT/project/install.sh" <<'MOCK'
#!/bin/bash
printf 'install %s\n' "$*" >> "$STORAGE_START_TEST_CALLS"
[[ "$STORAGE_START_TEST_CASE" != install_failure ]] || exit 1
MOCK
chmod +x "$STORAGE_START_TEST_ROOT/bin/"*

run_case() {
  local fixture="$1" expected_status="$2" expected_calls="$3" status=0
  shift 3
  : > "$STORAGE_START_TEST_ROOT/calls"
  STORAGE_START_TEST_CASE="$fixture" \
  STORAGE_START_TEST_CALLS="$STORAGE_START_TEST_ROOT/calls" \
  STORAGE_INSTALL_DESTINATION="$STORAGE_START_TEST_ROOT/Applications" \
  PATH="$STORAGE_START_TEST_ROOT/bin:$PATH" \
    bash "$STORAGE_START_TEST_ROOT/project/start.sh" "$@" \
      > "$STORAGE_START_TEST_ROOT/output" 2>&1 || status=$?
  if [[ "$status" -ne "$expected_status" ||
        "$(cat "$STORAGE_START_TEST_ROOT/calls")" != "$expected_calls" ]]; then
    cat "$STORAGE_START_TEST_ROOT/output" "$STORAGE_START_TEST_ROOT/calls" >&2
    printf 'FAIL start %s %s: exit %s, expected %s\n' \
      "$fixture" "$*" "$status" "$expected_status" >&2
    exit 1
  fi
}

mkdir -p "$STORAGE_START_TEST_ROOT/Applications"
build_app="$STORAGE_START_TEST_ROOT/project/build/DerivedData/Build/Products/Debug/StorageScope.app"
installed_app="$STORAGE_START_TEST_ROOT/Applications/StorageScope.app"

run_case success 0 "xcodebuild CODE_SIGNING_ALLOWED=YES build
open $build_app"
printf 'PASS start builds and launches the build product without installing\n'

run_case success 0 "xcodebuild clean build
install --app $build_app --destination $STORAGE_START_TEST_ROOT/Applications
open $installed_app" rebuild
printf 'PASS start rebuild installs the build product and launches the installed app\n'

run_case build_failure 65 'xcodebuild clean build' rebuild
run_case install_failure 1 "xcodebuild clean build
install --app $build_app --destination $STORAGE_START_TEST_ROOT/Applications" rebuild
printf 'PASS start rebuild stops before launching when the build or install fails\n'
printf 'All start script tests passed.\n'
