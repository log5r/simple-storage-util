import Darwin
import Foundation

private enum RestoreTestFailure: Error, CustomStringConvertible {
    case assertion(String)
    var description: String { switch self { case let .assertion(message): return message } }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw RestoreTestFailure.assertion(message) }
}

private func expectThrows(_ message: String, _ operation: () throws -> Void) throws {
    do { try operation() }
    catch { return }
    throw RestoreTestFailure.assertion(message)
}

private struct RestoreFixture {
    let root: URL
    let home: URL
    let downloads: URL
    let trash: URL
    let original: URL
    let source: URL
    let contents = Data("StorageScope restore fixture\n日本語の内容も保持します。\n".utf8)
    let record: RestoreRecord

    static func make(in root: URL, name: String = "original.txt") async throws -> RestoreFixture {
        let fm = FileManager.default
        let home = root.appendingPathComponent("home", isDirectory: true)
        let downloads = home.appendingPathComponent("Downloads", isDirectory: true)
        let trash = home.appendingPathComponent(".Trash", isDirectory: true)
        try fm.createDirectory(at: downloads, withIntermediateDirectories: true)
        try fm.createDirectory(at: trash, withIntermediateDirectories: true)
        let original = downloads.appendingPathComponent(name)
        let source = trash.appendingPathComponent("renamed-by-trash-\(name)")
        let contents = Data("StorageScope restore fixture\n日本語の内容も保持します。\n".utf8)
        try contents.write(to: original)
        let scan = await StorageScanner.scan(url: original) { _ in }
        let item = try TrashSafety.prepare([scan.root], scanRoot: downloads, homeDirectory: home).items[0]
        try fm.moveItem(at: original, to: source)
        let record = try RestoreSafety.makeRecord(item: item, trashURL: source)
        return RestoreFixture(root: root, home: home, downloads: downloads, trash: trash,
                              original: original, source: source, record: record)
    }
}

@main
struct RestoreSafetyTests {
    static func main() async throws {
        setbuf(stdout, nil)
        let fm = FileManager.default
        guard let temporaryPath = realpath(fm.temporaryDirectory.path, nil) else {
            throw RestoreTestFailure.assertion("Cannot resolve the temporary fixture location")
        }
        let temporary = URL(fileURLWithPath: String(cString: temporaryPath), isDirectory: true)
        free(temporaryPath)
        let root = temporary.appendingPathComponent("RestoreSafetyTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        func fixture(_ name: String) async throws -> RestoreFixture {
            try await RestoreFixture.make(in: root.appendingPathComponent(name, isDirectory: true))
        }
        func rejected(_ fixture: RestoreFixture, _ message: String) throws {
            let result = RestoreExecutor.execute(fixture.record)
            try expect(!result.restored && result.message != nil, message)
        }

        let ordinary = try await fixture("ordinary")
        // Previewing the file may change access time; this must not invalidate restoration.
        let previewed = try Data(contentsOf: ordinary.source)
        try expect(previewed == ordinary.contents, "Fixture contents must match")
        let completed = RestoreExecutor.execute(ordinary.record)
        try expect(completed.restored && completed.message == nil, "An unchanged item must restore successfully")
        let restoredContents = try Data(contentsOf: ordinary.original)
        try expect(restoredContents == ordinary.contents && !fm.fileExists(atPath: ordinary.source.path),
                   "Restore must move the original bytes back to the exact original location")
        try rejected(ordinary, "A repeated restore must not act on an already restored item")
        print("PASS exact original location, preserved bytes, changed access time and repeat protection")

        let attributesOnly = try await fixture("ctime-only")
        let originalMode = attributesOnly.record.snapshot.mode & 0o777
        let temporaryMode: mode_t = originalMode == 0o600 ? 0o644 : 0o600
        try expect(chmod(attributesOnly.source.path, temporaryMode) == 0
                   && chmod(attributesOnly.source.path, originalMode) == 0,
                   "The ctime-only fixture must change and restore permissions")
        guard let changedAttributes = FileSnapshot.read(at: attributesOnly.source) else {
            throw RestoreTestFailure.assertion("The ctime-only fixture must remain readable")
        }
        try expect(changedAttributes != attributesOnly.record.snapshot
                   && changedAttributes.matchesAfterMove(attributesOnly.record.snapshot),
                   "The fixture must change ctime while preserving inode, mode, size and all stable timestamps")
        try expect(RestoreExecutor.notice(attributesOnly.record) != nil
                   && RestoreExecutor.restriction(attributesOnly.record) == nil,
                   "ctime-only drift must produce a review notice while keeping the exact inode restorable")
        let attributesResult = RestoreExecutor.execute(attributesOnly.record)
        let attributeContents = try Data(contentsOf: attributesOnly.original)
        try expect(attributesResult.restored && attributeContents == attributesOnly.contents,
                   "A recorded inode with only ctime drift must restore without changing its bytes")
        print("PASS ctime-only attribute notice and exact-inode restoration")

        // Known-path access needs search permission, not permission to enumerate
        // directory contents. This models macOS Trash's separate list protection.
        if getuid() != 0 {
            let searchHome = root.appendingPathComponent("search-only/home")
            let searchDownloads = searchHome.appendingPathComponent("Downloads")
            let searchTrash = searchHome.appendingPathComponent(".Trash")
            try fm.createDirectory(at: searchDownloads, withIntermediateDirectories: true)
            try fm.createDirectory(at: searchTrash, withIntermediateDirectories: true)
            defer { chmod(searchDownloads.path, 0o700); chmod(searchTrash.path, 0o700) }
            let searchOriginal = searchDownloads.appendingPathComponent("known.txt")
            let searchSource = searchTrash.appendingPathComponent("known.txt")
            try ordinary.contents.write(to: searchOriginal)
            try expect(chmod(searchDownloads.path, 0o300) == 0 && chmod(searchTrash.path, 0o300) == 0,
                       "The known-path fixture must allow write/search but deny directory listing")
            let listing = open(searchTrash.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            if listing >= 0 { close(listing) }
            try expect(listing < 0, "Opening this fixture for directory enumeration must be denied")
            let searchScan = await StorageScanner.scan(url: searchOriginal) { _ in }
            let searchPlan = try TrashSafety.prepare([searchScan.root], scanRoot: searchDownloads,
                                                    homeDirectory: searchHome).items[0]
            try fm.moveItem(at: searchOriginal, to: searchSource)
            let searchRecord = try RestoreSafety.makeRecord(item: searchPlan, trashURL: searchSource)
            let searchResult = RestoreExecutor.execute(searchRecord)
            let searchContents = try Data(contentsOf: searchOriginal)
            try expect(searchResult.restored && searchContents == ordinary.contents
                       && !fm.fileExists(atPath: searchSource.path),
                       "Known-item capture and restoration must work without directory listing permission")
            print("PASS search-only directory capture and restoration without listing")
        }

        let collision = try await fixture("existing-file")
        let otherContents = Data("Existing file must never be overwritten".utf8)
        try otherContents.write(to: collision.original)
        try rejected(collision, "An existing destination file must block restoration")
        let existingFile = try Data(contentsOf: collision.original)
        let stillInTrash = try Data(contentsOf: collision.source)
        try expect(existingFile == otherContents && stillInTrash == collision.contents,
                   "Both the existing destination and trash source must retain their contents")

        let directory = try await fixture("existing-directory")
        try fm.createDirectory(at: directory.original, withIntermediateDirectories: false)
        let marker = directory.original.appendingPathComponent("keep.txt")
        try otherContents.write(to: marker)
        try rejected(directory, "An existing destination directory must block restoration")
        let markerContents = try Data(contentsOf: marker)
        try expect(markerContents == otherContents && fm.fileExists(atPath: directory.source.path),
                   "Existing destination directories must remain untouched")

        let dangling = try await fixture("existing-dangling-symlink")
        let missingTarget = dangling.root.appendingPathComponent("does-not-exist")
        try fm.createSymbolicLink(at: dangling.original, withDestinationURL: missingTarget)
        try rejected(dangling, "A dangling destination symlink must count as a collision")
        let linkTarget = try fm.destinationOfSymbolicLink(atPath: dangling.original.path)
        try expect(linkTarget == missingTarget.path && fm.fileExists(atPath: dangling.source.path),
                   "A dangling symlink must not be replaced or followed")

        let caseCollision = try await fixture("case-collision")
        let capitalized = caseCollision.downloads.appendingPathComponent("ORIGINAL.TXT")
        try otherContents.write(to: capitalized)
        if fm.fileExists(atPath: caseCollision.original.path) {
            try rejected(caseCollision, "Case-insensitive filename collisions must block restoration")
            let capitalizedContents = try Data(contentsOf: capitalized)
            try expect(capitalizedContents == otherContents && fm.fileExists(atPath: caseCollision.source.path),
                       "Case-insensitive collisions must preserve both items")
        } else {
            print("SKIP case-insensitive collision: fixture filesystem is case sensitive")
        }
        print("PASS file, directory, dangling symlink and case-insensitive destination collisions")

        let late = try await fixture("late-destination")
        let lateResult = RestoreExecutor.execute(late.record) {
            try otherContents.write(to: late.original)
        }
        try expect(!lateResult.restored, "An item created after preflight must block the final move")
        let lateContents = try Data(contentsOf: late.original)
        let lateSource = try Data(contentsOf: late.source)
        try expect(lateContents == otherContents && lateSource == late.contents,
                   "The exclusive OS rename must preserve both sides of a late collision")
        let finalCollision = try await fixture("final-destination")
        let finalResult = RestoreExecutor.execute(finalCollision.record, beforeMove: {}, beforeRename: {
            try otherContents.write(to: finalCollision.original)
        })
        let finalDestinationContents = try Data(contentsOf: finalCollision.original)
        let finalSourceContents = try Data(contentsOf: finalCollision.source)
        try expect(!finalResult.restored && finalDestinationContents == otherContents
                   && finalSourceContents == finalCollision.contents,
                   "RENAME_EXCL must preserve a destination created after the very last validation")

        let finalLink = try await fixture("final-dangling-link")
        let finalLinkTarget = finalLink.root.appendingPathComponent("missing")
        let finalLinkResult = RestoreExecutor.execute(finalLink.record, beforeMove: {}, beforeRename: {
            try fm.createSymbolicLink(at: finalLink.original, withDestinationURL: finalLinkTarget)
        })
        let finalLinkContents = try fm.destinationOfSymbolicLink(atPath: finalLink.original.path)
        try expect(!finalLinkResult.restored && finalLinkContents == finalLinkTarget.path
                   && fm.fileExists(atPath: finalLink.source.path),
                   "RENAME_EXCL must preserve a dangling symlink created after the last validation")
        print("PASS destinations created before and after the last validation and exclusive OS rename")

        let replacedParent = try await fixture("replaced-original-parent")
        try fm.moveItem(at: replacedParent.downloads, to: replacedParent.home.appendingPathComponent("old-downloads"))
        try fm.createDirectory(at: replacedParent.downloads, withIntermediateDirectories: false)
        try rejected(replacedParent, "A replacement original parent must be rejected")
        try expect(fm.fileExists(atPath: replacedParent.source.path)
                   && !fm.fileExists(atPath: replacedParent.original.path),
                   "Replacing the original parent must leave the source in trash")

        let linkedParent = try await fixture("linked-original-parent")
        let actualParent = linkedParent.home.appendingPathComponent("old-downloads")
        try fm.moveItem(at: linkedParent.downloads, to: actualParent)
        try fm.createSymbolicLink(at: linkedParent.downloads, withDestinationURL: actualParent)
        try rejected(linkedParent, "An original parent changed into a symlink must be rejected")
        try expect(fm.fileExists(atPath: linkedParent.source.path)
                   && !fm.fileExists(atPath: actualParent.appendingPathComponent("original.txt").path),
                   "Restoration must not follow a substituted parent symlink")

        let missingParent = try await fixture("missing-original-parent")
        try fm.removeItem(at: missingParent.downloads)
        try rejected(missingParent, "A missing original parent must be rejected")
        try expect(!fm.fileExists(atPath: missingParent.downloads.path)
                   && fm.fileExists(atPath: missingParent.source.path),
                   "Restoration must never recreate missing parent directories")
        print("PASS original parent replacement, symlink substitution and missing parent")

        let replacedTrash = try await fixture("replaced-trash-parent")
        let movedTrash = replacedTrash.home.appendingPathComponent("old-trash")
        try fm.moveItem(at: replacedTrash.trash, to: movedTrash)
        try fm.createDirectory(at: replacedTrash.trash, withIntermediateDirectories: false)
        try replacedTrash.contents.write(to: replacedTrash.source)
        try rejected(replacedTrash, "A replacement trash directory must be rejected")
        try expect(fm.fileExists(atPath: replacedTrash.source.path)
                   && fm.fileExists(atPath: movedTrash.appendingPathComponent(replacedTrash.source.lastPathComponent).path)
                   && !fm.fileExists(atPath: replacedTrash.original.path),
                   "Replacing the trash parent must not move either source")

        let linkedTrash = try await fixture("linked-trash-parent")
        let actualTrash = linkedTrash.home.appendingPathComponent("old-trash")
        try fm.moveItem(at: linkedTrash.trash, to: actualTrash)
        try fm.createSymbolicLink(at: linkedTrash.trash, withDestinationURL: actualTrash)
        try rejected(linkedTrash, "A trash parent replaced by a symlink must be rejected even for the same inode")
        try expect(fm.fileExists(atPath: actualTrash.appendingPathComponent(linkedTrash.source.lastPathComponent).path)
                   && !fm.fileExists(atPath: linkedTrash.original.path),
                   "Restoration must not follow a substituted trash-directory symlink")
        print("PASS trash parent replacement and symlink substitution")

        let changed = try await fixture("changed-source")
        let handle = try FileHandle(forWritingTo: changed.source)
        try handle.write(contentsOf: otherContents)
        try handle.close()
        try rejected(changed, "Modified trash contents must require manual review")
        try expect(fm.fileExists(atPath: changed.source.path) && !fm.fileExists(atPath: changed.original.path),
                   "Modified trash contents must stay in place")

        let replacedSource = try await fixture("replaced-source")
        let replacement = replacedSource.root.appendingPathComponent("replacement.txt")
        try replacedSource.contents.write(to: replacement)
        try fm.removeItem(at: replacedSource.source)
        try fm.moveItem(at: replacement, to: replacedSource.source)
        try rejected(replacedSource, "An identical-byte replacement must be rejected by file identity")

        let sourceLink = try await fixture("source-symlink")
        let target = sourceLink.root.appendingPathComponent("keep-target.txt")
        try otherContents.write(to: target)
        try fm.removeItem(at: sourceLink.source)
        try fm.createSymbolicLink(at: sourceLink.source, withDestinationURL: target)
        try rejected(sourceLink, "A source replaced by a symlink must not be restored")
        let untouchedTarget = try Data(contentsOf: target)
        try expect(untouchedTarget == otherContents && !fm.fileExists(atPath: sourceLink.original.path),
                   "A source symlink's target must remain untouched")

        let hardlinked = try await fixture("source-hardlink")
        try fm.linkItem(at: hardlinked.source, to: hardlinked.root.appendingPathComponent("linked.txt"))
        try rejected(hardlinked, "A new hardlink to the trash source must invalidate the record")

        let vanished = try await fixture("missing-source")
        try fm.removeItem(at: vanished.source)
        try rejected(vanished, "A missing trash item must not create an empty restored file")
        try expect(!fm.fileExists(atPath: vanished.original.path), "Missing trash files must stay missing")
        print("PASS modified, replaced, symbolic-linked, hard-linked and missing source rejection")

        let lateChanged = try await fixture("late-source-mutation")
        let lateChangedResult = RestoreExecutor.execute(lateChanged.record) {
            let writer = try FileHandle(forWritingTo: lateChanged.source)
            try writer.write(contentsOf: otherContents)
            try writer.close()
        }
        try expect(!lateChangedResult.restored && fm.fileExists(atPath: lateChanged.source.path)
                   && !fm.fileExists(atPath: lateChanged.original.path),
                   "Final source validation must reject mutation after preflight")
        let lateParent = try await fixture("late-parent-mutation")
        let movedLateParent = lateParent.home.appendingPathComponent("moved-downloads")
        let lateParentResult = RestoreExecutor.execute(lateParent.record) {
            try fm.moveItem(at: lateParent.downloads, to: movedLateParent)
            try fm.createDirectory(at: lateParent.downloads, withIntermediateDirectories: false)
        }
        try expect(!lateParentResult.restored && fm.fileExists(atPath: lateParent.source.path)
                   && !fm.fileExists(atPath: lateParent.original.path)
                   && !fm.fileExists(atPath: movedLateParent.appendingPathComponent("original.txt").path),
                   "Parent replacement after preflight must not redirect the final move into either directory")
        print("PASS final source and parent revalidation")

        let captureHome = root.appendingPathComponent("capture-parent-change/home")
        let captureDownloads = captureHome.appendingPathComponent("Downloads")
        let captureTrash = captureHome.appendingPathComponent(".Trash")
        try fm.createDirectory(at: captureDownloads, withIntermediateDirectories: true)
        try fm.createDirectory(at: captureTrash, withIntermediateDirectories: true)
        let captureOriginal = captureDownloads.appendingPathComponent("original.txt")
        let captureSource = captureTrash.appendingPathComponent("original.txt")
        try otherContents.write(to: captureOriginal)
        let captureScan = await StorageScanner.scan(url: captureOriginal) { _ in }
        let capturePlan = try TrashSafety.prepare([captureScan.root], scanRoot: captureDownloads,
                                                  homeDirectory: captureHome).items[0]
        try fm.moveItem(at: captureOriginal, to: captureSource)
        let renamedCaptureParent = captureHome.appendingPathComponent("renamed-downloads")
        try fm.moveItem(at: captureDownloads, to: renamedCaptureParent)
        try fm.createSymbolicLink(at: captureDownloads, withDestinationURL: renamedCaptureParent)
        try expectThrows("Capture must reject a parent symlink substituted after the reviewed trash plan") {
            _ = try RestoreSafety.makeRecord(item: capturePlan, trashURL: captureSource)
        }
        let concurrentHome = root.appendingPathComponent("capture-conflict/home")
        let concurrentDownloads = concurrentHome.appendingPathComponent("Downloads")
        let concurrentTrash = concurrentHome.appendingPathComponent(".Trash")
        try fm.createDirectory(at: concurrentDownloads, withIntermediateDirectories: true)
        try fm.createDirectory(at: concurrentTrash, withIntermediateDirectories: true)
        let concurrentOriginal = concurrentDownloads.appendingPathComponent("original.txt")
        let concurrentSource = concurrentTrash.appendingPathComponent("original.txt")
        try ordinary.contents.write(to: concurrentOriginal)
        let concurrentScan = await StorageScanner.scan(url: concurrentOriginal) { _ in }
        let concurrentPlan = try TrashSafety.prepare([concurrentScan.root], scanRoot: concurrentDownloads,
                                                     homeDirectory: concurrentHome).items[0]
        try fm.moveItem(at: concurrentOriginal, to: concurrentSource)
        try otherContents.write(to: concurrentOriginal)
        let concurrentRecord = try RestoreSafety.makeRecord(item: concurrentPlan, trashURL: concurrentSource)
        let concurrentResult = RestoreExecutor.execute(concurrentRecord)
        let concurrentExistingData = try Data(contentsOf: concurrentOriginal)
        let concurrentTrashedData = try Data(contentsOf: concurrentSource)
        try expect(!concurrentResult.restored && concurrentExistingData == otherContents
                   && concurrentTrashedData == ordinary.contents,
                   "A new original-path collision must not lose the restore record or overwrite either file")
        print("PASS capture-time original-parent symlink substitution and immediate filename conflict")

        // Journal tests are below so they also exercise a real pending restore record.
        let pending = try await fixture("persistent")
        let journalURL = root.appendingPathComponent("journal/restore-history.json")
        let journal = RestoreJournal(url: journalURL)
        try journal.prepare()
        let initiallyLoaded = try journal.load()
        try expect(initiallyLoaded.isEmpty, "A newly prepared journal must start empty")
        try journal.save([pending.record])
        let reloaded = try RestoreJournal(url: journalURL).load()
        try expect(reloaded.count == 1 && reloaded[0].id == pending.record.id
                   && reloaded[0].originalURL == pending.original && reloaded[0].trashURL == pending.source,
                   "Restore history must survive reopening with exact paths and record identity")
        let persistentResult = RestoreExecutor.execute(reloaded[0])
        try expect(persistentResult.restored, "A record loaded after relaunch must restore its item")
        try journal.save([])
        let afterRemoval = try journal.load()
        try expect(afterRemoval.isEmpty, "Successful records must be removable from the journal")
        try expectThrows("Duplicate record identities must not be saved") {
            try journal.save([pending.record, pending.record])
        }
        let afterDuplicateRejection = try journal.load()
        try expect(afterDuplicateRejection.isEmpty, "Rejected duplicate history must preserve the existing journal")
        var privateMetadata = stat()
        try expect(journalURL.path.withCString { lstat($0, &privateMetadata) } == 0
                   && privateMetadata.st_mode & 0o777 == 0o600,
                   "Journal metadata must be readable and writable only by its owner")
        do {
            let lease = try journal.acquireLock()
            try withExtendedLifetime(lease) {
                try expectThrows("Two app instances must not acquire the journal mutation lock together") {
                    _ = try RestoreJournal(url: journalURL).acquireLock()
                }
            }
        }
        let subsequentLease = try RestoreJournal(url: journalURL).acquireLock()
        withExtendedLifetime(subsequentLease) {}
        print("PASS persistent journal round trip, private permissions, duplicate rejection and batch locking")

        let newerVersion = Data("{\"version\": 999, \"records\": []}".utf8)
        try newerVersion.write(to: journalURL)
        try expectThrows("Unknown journal versions must fail closed") { _ = try journal.load() }
        let preservedVersion = try Data(contentsOf: journalURL)
        try expect(preservedVersion == newerVersion, "Unknown-version history must not be silently migrated or cleared")

        let corruptData = Data("not a restore journal".utf8)
        try corruptData.write(to: journalURL)
        try expectThrows("A corrupt journal must fail closed") { _ = try journal.load() }
        let preservedCorruptData = try Data(contentsOf: journalURL)
        try expect(preservedCorruptData == corruptData, "Loading a corrupt journal must not replace its contents")

        let symlinkJournalURL = journalURL.deletingLastPathComponent().appendingPathComponent("linked-journal.json")
        let untouchedJournal = root.appendingPathComponent("keep-journal.json")
        try otherContents.write(to: untouchedJournal)
        try fm.createSymbolicLink(at: symlinkJournalURL, withDestinationURL: untouchedJournal)
        let linkedJournal = RestoreJournal(url: symlinkJournalURL)
        try expectThrows("A symlink journal must not be loaded") { _ = try linkedJournal.load() }
        try expectThrows("A symlink journal must not be overwritten") { try linkedJournal.save([]) }
        let untouchedJournalContents = try Data(contentsOf: untouchedJournal)
        try expect(untouchedJournalContents == otherContents, "Journal persistence must not follow symlinks")
        print("PASS corrupt history and journal symlink rejection")
        print("All restore safety tests passed. Only temporary fixture files were moved.")
    }
}
