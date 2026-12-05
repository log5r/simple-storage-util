#!/bin/bash
set -euo pipefail

STORAGE_PROJECT_ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd)"
STORAGE_TEST_BUILD="$(mktemp -d "${TMPDIR:-/tmp}/SimpleStorageUtil-tests.XXXXXX")"
trap 'rm -rf "$STORAGE_TEST_BUILD"' EXIT

bash "$STORAGE_PROJECT_ROOT/Tests/InstallScriptTests.sh"
bash "$STORAGE_PROJECT_ROOT/Tests/StartScriptTests.sh"

xcrun swiftc -swift-version 5 \
  -module-cache-path "$STORAGE_TEST_BUILD/module-cache" \
  "$STORAGE_PROJECT_ROOT/Shared/LocalFileAccess.swift" \
  "$STORAGE_PROJECT_ROOT/Shared/VolumeInfo.swift" \
  "$STORAGE_PROJECT_ROOT/Shared/StorageCategorySnapshot.swift" \
  "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/StorageScanner.swift" \
  "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/StorageCategoryAnalyzer.swift" \
  "$STORAGE_PROJECT_ROOT/Tests/StorageCategoryTests.swift" \
  -o "$STORAGE_TEST_BUILD/category-tests"
"$STORAGE_TEST_BUILD/category-tests"

xcrun swiftc -swift-version 5 \
  -module-cache-path "$STORAGE_TEST_BUILD/module-cache" \
  "$STORAGE_PROJECT_ROOT/Shared/LocalFileAccess.swift" \
  "$STORAGE_PROJECT_ROOT/Shared/VolumeInfo.swift" \
  "$STORAGE_PROJECT_ROOT/Tests/VolumeInfoTests.swift" \
  -o "$STORAGE_TEST_BUILD/volume-info-tests"
"$STORAGE_TEST_BUILD/volume-info-tests"

xcrun swiftc -swift-version 5 \
  -module-cache-path "$STORAGE_TEST_BUILD/module-cache" \
  "$STORAGE_PROJECT_ROOT/Shared/LocalFileAccess.swift" \
  "$STORAGE_PROJECT_ROOT/Shared/VolumeInfo.swift" \
  "$STORAGE_PROJECT_ROOT/Shared/StorageCategorySnapshot.swift" \
  "$STORAGE_PROJECT_ROOT/StorageWidgetExtension/StorageWidgetProvider.swift" \
  "$STORAGE_PROJECT_ROOT/Tests/StorageWidgetProviderTests.swift" \
  -o "$STORAGE_TEST_BUILD/widget-provider-tests"
"$STORAGE_TEST_BUILD/widget-provider-tests"

xcrun swiftc -swift-version 5 \
  -module-cache-path "$STORAGE_TEST_BUILD/module-cache" \
  "$STORAGE_PROJECT_ROOT/Shared/LocalFileAccess.swift" \
  "$STORAGE_PROJECT_ROOT/Shared/VolumeInfo.swift" \
  "$STORAGE_PROJECT_ROOT/Shared/StorageCategorySnapshot.swift" \
  "$STORAGE_PROJECT_ROOT/StorageWidgetExtension/StorageWidgetProvider.swift" \
  "$STORAGE_PROJECT_ROOT/StorageWidgetExtension/StorageWidgetView.swift" \
  "$STORAGE_PROJECT_ROOT/Tests/StorageWidgetRenderingTests.swift" \
  -o "$STORAGE_TEST_BUILD/widget-rendering-tests"
"$STORAGE_TEST_BUILD/widget-rendering-tests"

xcrun swiftc -swift-version 5 \
  -module-cache-path "$STORAGE_TEST_BUILD/module-cache" \
  "$STORAGE_PROJECT_ROOT/Shared/LocalFileAccess.swift" \
  "$STORAGE_PROJECT_ROOT/Shared/VolumeInfo.swift" \
  "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/StorageScanner.swift" \
  "$STORAGE_PROJECT_ROOT/Tests/StorageScannerTests.swift" \
  -o "$STORAGE_TEST_BUILD/scanner-tests"
"$STORAGE_TEST_BUILD/scanner-tests"

xcrun swiftc -swift-version 5 \
  -module-cache-path "$STORAGE_TEST_BUILD/module-cache" \
  "$STORAGE_PROJECT_ROOT/Shared/LocalFileAccess.swift" \
  "$STORAGE_PROJECT_ROOT/Shared/VolumeInfo.swift" \
  "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/StorageScanner.swift" \
  "$STORAGE_PROJECT_ROOT/Tests/CloudScanTests.swift" \
  -o "$STORAGE_TEST_BUILD/cloud-scan-tests"
"$STORAGE_TEST_BUILD/cloud-scan-tests"

xcrun swiftc -swift-version 5 \
  -module-cache-path "$STORAGE_TEST_BUILD/module-cache" \
  "$STORAGE_PROJECT_ROOT/Shared/LocalFileAccess.swift" \
  "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/StorageScanner.swift" \
  "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/Theme.swift" \
  "$STORAGE_PROJECT_ROOT/Tests/StorageSizePresentationTests.swift" \
  -o "$STORAGE_TEST_BUILD/size-presentation-tests"
"$STORAGE_TEST_BUILD/size-presentation-tests"

xcrun swiftc -swift-version 5 \
  -module-cache-path "$STORAGE_TEST_BUILD/module-cache" \
  "$STORAGE_PROJECT_ROOT/Shared/LocalFileAccess.swift" \
  "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/StorageScanner.swift" \
  "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/StorageReport.swift" \
  "$STORAGE_PROJECT_ROOT/Tests/StorageReportTests.swift" \
  -o "$STORAGE_TEST_BUILD/report-tests"
"$STORAGE_TEST_BUILD/report-tests"

for STORAGE_TEST_SUITE in StorageStore StorageReportStore; do
  xcrun swiftc -swift-version 5 \
    -module-cache-path "$STORAGE_TEST_BUILD/module-cache" \
    "$STORAGE_PROJECT_ROOT/Shared/LocalFileAccess.swift" \
    "$STORAGE_PROJECT_ROOT/Shared/VolumeInfo.swift" \
    "$STORAGE_PROJECT_ROOT/Shared/StorageCategorySnapshot.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/StorageScanner.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/StorageReport.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/CleanupPolicy.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/CleanupFolderPolicy.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/TrashSafety.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/TrashExecutor.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/RestoreSafety.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/RestoreJournal.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/FullDiskAccess.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/ExternalStorage.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/RelocationPolicy.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/RelocationStore.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/StorageCategoryAnalyzer.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/StorageStore.swift" \
    "$STORAGE_PROJECT_ROOT/Tests/${STORAGE_TEST_SUITE}Tests.swift" \
    -o "$STORAGE_TEST_BUILD/$STORAGE_TEST_SUITE-tests"
  "$STORAGE_TEST_BUILD/$STORAGE_TEST_SUITE-tests"
done

for STORAGE_TEST_SUITE in CleanupPolicy TrashSafety TrashExecutor RestoreSafety FullDiskAccess; do
  xcrun swiftc -swift-version 5 \
    -module-cache-path "$STORAGE_TEST_BUILD/module-cache" \
    "$STORAGE_PROJECT_ROOT/Shared/LocalFileAccess.swift" \
    "$STORAGE_PROJECT_ROOT/Shared/VolumeInfo.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/StorageScanner.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/CleanupPolicy.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/CleanupFolderPolicy.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/TrashSafety.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/TrashExecutor.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/RestoreSafety.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/RestoreJournal.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/FullDiskAccess.swift" \
    "$STORAGE_PROJECT_ROOT/Tests/${STORAGE_TEST_SUITE}Tests.swift" \
    -o "$STORAGE_TEST_BUILD/$STORAGE_TEST_SUITE-tests"
  "$STORAGE_TEST_BUILD/$STORAGE_TEST_SUITE-tests"
done

xcrun swiftc -swift-version 5 \
  -module-cache-path "$STORAGE_TEST_BUILD/module-cache" \
  "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/ExternalStorage.swift" \
  "$STORAGE_PROJECT_ROOT/Tests/ExternalStorageTests.swift" \
  -o "$STORAGE_TEST_BUILD/external-storage-tests"
"$STORAGE_TEST_BUILD/external-storage-tests"

for STORAGE_TEST_SUITE in RelocationPolicy RelocationStore; do
  xcrun swiftc -swift-version 5 \
    -module-cache-path "$STORAGE_TEST_BUILD/module-cache" \
    "$STORAGE_PROJECT_ROOT/Shared/LocalFileAccess.swift" \
    "$STORAGE_PROJECT_ROOT/Shared/VolumeInfo.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/StorageScanner.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/ExternalStorage.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/RelocationPolicy.swift" \
    "$STORAGE_PROJECT_ROOT/SimpleStorageUtil/RelocationStore.swift" \
    "$STORAGE_PROJECT_ROOT/Tests/${STORAGE_TEST_SUITE}Tests.swift" \
    -o "$STORAGE_TEST_BUILD/$STORAGE_TEST_SUITE-tests"
  "$STORAGE_TEST_BUILD/$STORAGE_TEST_SUITE-tests"
done
