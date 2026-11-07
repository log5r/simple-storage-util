#!/bin/bash
set -euo pipefail

STORAGE_PROJECT_ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd)"
STORAGE_TEST_BUILD="$(mktemp -d "${TMPDIR:-/tmp}/SimpleStorageUtil-tests.XXXXXX")"
trap 'rm -rf "$STORAGE_TEST_BUILD"' EXIT

xcrun swiftc -swift-version 5 \
  -module-cache-path "$STORAGE_TEST_BUILD/module-cache" \
  "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/StorageScanner.swift" \
  "$STORAGE_PROJECT_ROOT/Tests/StorageScannerTests.swift" \
  -o "$STORAGE_TEST_BUILD/scanner-tests"
"$STORAGE_TEST_BUILD/scanner-tests"

xcrun swiftc -swift-version 5 \
  -module-cache-path "$STORAGE_TEST_BUILD/module-cache" \
  "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/StorageScanner.swift" \
  "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/CleanupPolicy.swift" \
  "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/TrashSafety.swift" \
  "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/TrashExecutor.swift" \
  "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/RestoreSafety.swift" \
  "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/RestoreJournal.swift" \
  "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/FullDiskAccess.swift" \
  "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/StorageStore.swift" \
  "$STORAGE_PROJECT_ROOT/Tests/StorageStoreTests.swift" \
  -o "$STORAGE_TEST_BUILD/store-tests"
"$STORAGE_TEST_BUILD/store-tests"

for STORAGE_TEST_SUITE in CleanupPolicy TrashSafety TrashExecutor RestoreSafety FullDiskAccess; do
  xcrun swiftc -swift-version 5 \
    -module-cache-path "$STORAGE_TEST_BUILD/module-cache" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/StorageScanner.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/CleanupPolicy.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/TrashSafety.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/TrashExecutor.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/RestoreSafety.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/RestoreJournal.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/FullDiskAccess.swift" \
    "$STORAGE_PROJECT_ROOT/Tests/${STORAGE_TEST_SUITE}Tests.swift" \
    -o "$STORAGE_TEST_BUILD/$STORAGE_TEST_SUITE-tests"
  "$STORAGE_TEST_BUILD/$STORAGE_TEST_SUITE-tests"
done
