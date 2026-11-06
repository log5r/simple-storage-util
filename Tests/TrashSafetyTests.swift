import Darwin
import Foundation

private enum SafetyTestFailure: Error, CustomStringConvertible {
    case assertion(String)
    var description: String { switch self { case let .assertion(message): return message } }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() { throw SafetyTestFailure.assertion(message) }
}

private func scannedEntry(_ url: URL) async -> StorageEntry {
    await StorageScanner.scan(url: url) { _ in }.root
}

@main
struct TrashSafetyTests {
    static func main() async throws {
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent("TrashSafetyTests-\(UUID().uuidString)", isDirectory: true)
        let home = fixture.appendingPathComponent("home", isDirectory: true)
        let downloads = home.appendingPathComponent("Downloads", isDirectory: true)
        try fm.createDirectory(at: downloads, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: fixture) }

        func write(_ name: String, data: Data = Data(repeating: 1, count: 4096)) throws -> URL {
            let url = downloads.appendingPathComponent(name)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
            return url
        }

        let first = try write("ordinary.txt")
        let firstEntry = await scannedEntry(first)
        try expect(TrashSafety.pathRestriction(first, homeDirectory: home) == nil, "A normal personal file must be eligible")
        try expect(TrashSafety.restriction(firstEntry, scanRoot: downloads, homeDirectory: home) == nil,
                   "Fresh scan must remain eligible")
        let plan = try TrashSafety.prepare([firstEntry], scanRoot: downloads, homeDirectory: home)
        try expect(plan.items.count == 1 && plan.totalBytes == firstEntry.allocatedSize, "Plan must preserve exact selected files and bytes")
        try expect(TrashSafety.validate(plan.items[0], scanRoot: downloads, homeDirectory: home) == nil,
                   "Unchanged confirmation must validate")
        try expect(TrashSafety.restriction(firstEntry, scanRoot: first, homeDirectory: home) != nil, "Scan root itself must be protected")
        try expect(TrashSafety.pathRestriction(downloads, homeDirectory: home) != nil, "Allowed folder root must be protected")
        try expect(TrashSafety.pathRestriction(downloads.appendingPathComponent("missing"), homeDirectory: home) != nil,
                   "Missing files must be rejected")
        do {
            _ = try TrashSafety.prepare([], scanRoot: downloads, homeDirectory: home)
            throw SafetyTestFailure.assertion("An empty selection must not produce a plan")
        } catch is TrashSafetyError {}
        do {
            _ = try TrashSafety.prepare([firstEntry, firstEntry], scanRoot: downloads, homeDirectory: home)
            throw SafetyTestFailure.assertion("Duplicate selection must not produce a plan")
        } catch is TrashSafetyError {}
        print("PASS explicit file selection, exact plan, protected roots and duplicate rejection")

        // Mutation before confirmation must fail even though inode remains unchanged.
        try Data(repeating: 2, count: 8192).write(to: first)
        try expect(TrashSafety.restriction(firstEntry, scanRoot: downloads, homeDirectory: home) != nil,
                   "A stale scan must not authorize modified content")
        try expect(TrashSafety.validate(plan.items[0], scanRoot: downloads, homeDirectory: home) != nil,
                   "Post-confirmation modifications must be rejected")
        do {
            _ = try TrashSafety.prepare([firstEntry], scanRoot: downloads, homeDirectory: home)
            throw SafetyTestFailure.assertion("Preparing a modified file must fail")
        } catch is TrashSafetyError {}

        let replace = try write("replace.txt")
        let replacementPlan = try TrashSafety.prepare([await scannedEntry(replace)], scanRoot: downloads, homeDirectory: home)
        let replacement = try write("replacement.tmp")
        try fm.removeItem(at: replace)
        try fm.moveItem(at: replacement, to: replace)
        try expect(TrashSafety.validate(replacementPlan.items[0], scanRoot: downloads, homeDirectory: home) != nil,
                   "Same-sized replacement at the same path must be rejected")
        try fm.removeItem(at: replace)
        try expect(TrashSafety.validate(replacementPlan.items[0], scanRoot: downloads, homeDirectory: home) != nil,
                   "A vanished item must be rejected")
        print("PASS scan-time mutation, confirmation-time mutation, replacement and disappearance")

        let linked = try write("hardlink-original.txt")
        let linkedAlias = downloads.appendingPathComponent("hardlink-copy.txt")
        try fm.linkItem(at: linked, to: linkedAlias)
        try expect(TrashSafety.pathRestriction(linked, homeDirectory: home) != nil, "Hard links must be protected")
        let symbolic = downloads.appendingPathComponent("symbolic.txt")
        try fm.createSymbolicLink(at: symbolic, withDestinationURL: linked)
        try expect(TrashSafety.pathRestriction(symbolic, homeDirectory: home) != nil, "Symbolic links must be protected")
        let folder = downloads.appendingPathComponent("Folder")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try expect(TrashSafety.pathRestriction(folder, homeDirectory: home) != nil, "Directories cannot be batch deleted")
        for name in ["Store.db", "Store.SQLITE", "Store.sqlite3-wal", "Store.db-shm", "Store.realm", "cloud.icloud",
                     "Application.app/Contents/file.txt", "Photos.photoslibrary/original.jpg", "Report.pages/Contents/file.txt",
                     "Project/.git/objects/object", "Project/.svn/pristine/object", "Project/.hg/store/object",
                     "Backup/.ssh/id_ed25519", "Backup/.gnupg/private-keys-v1.d/key",
                     "Script.scptd/Contents/Resources/Scripts/main.scpt"] {
            let url = try write(name)
            try expect(TrashSafety.pathRestriction(url, homeDirectory: home) != nil, "Protected file must not be eligible: \(name)")
        }
        for name in ["installer.pkg", "archive.zip", "Project/source.swift"] {
            let url = try write(name)
            try expect(TrashSafety.pathRestriction(url, homeDirectory: home) == nil,
                       "Ordinary distribution files and source code remain available for manual review: \(name)")
        }
        let applicationSupport = home.appendingPathComponent("Library/Application Support/state.bin")
        try fm.createDirectory(at: applicationSupport.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1]).write(to: applicationSupport)
        try expect(TrashSafety.pathRestriction(applicationSupport, homeDirectory: home) != nil, "Application data is outside cleanup scope")
        print("PASS hardlinks, symlinks, folders, databases, cloud placeholders and package contents")

        // Bundle registration is not required for an on-disk script bundle to
        // contain application-managed files. Use Apple's compiler to reproduce
        // a real bundle, even when Launch Services returns isPackage == false.
        let scriptBundle = downloads.appendingPathComponent("Compiled.scptd")
        let compiler = Process()
        compiler.executableURL = URL(fileURLWithPath: "/usr/bin/osacompile")
        compiler.arguments = ["-o", scriptBundle.path, "-e", "return 1"]
        compiler.standardOutput = FileHandle.nullDevice
        compiler.standardError = FileHandle.nullDevice
        try compiler.run()
        compiler.waitUntilExit()
        try expect(compiler.terminationStatus == 0, "The real AppleScript bundle fixture must compile")
        let scriptFile = scriptBundle.appendingPathComponent("Contents/Resources/Scripts/main.scpt")
        try expect(fm.fileExists(atPath: scriptFile.path), "The compiled bundle must contain a script")
        try expect(TrashSafety.pathRestriction(scriptFile, homeDirectory: home) != nil,
                   "Script bundle internals must be protected independently of Launch Services")
        let unregisteredBundleFile = try write("Unregistered.custombundle/Contents/Resources/data.bin")
        _ = try write("Unregistered.custombundle/Contents/Info.plist")
        try expect(TrashSafety.pathRestriction(unregisteredBundleFile, homeDirectory: home) != nil,
                   "An unregistered standard bundle structure must protect its contained files")
        if getuid() != 0 {
            let uncertainBundleFile = try write("Unreadable.custom/Resources/data.bin")
            let info = try write("Unreadable.custom/Contents/Info.plist")
            let contents = info.deletingLastPathComponent()
            try expect(chmod(contents.path, 0) == 0, "The structural access-denial fixture must be prepared")
            defer { chmod(contents.path, 0o700) }
            try expect(TrashSafety.pathRestriction(uncertainBundleFile, homeDirectory: home) != nil,
                       "Unreadable bundle structure must fail closed instead of appearing absent")
            try expect(chmod(contents.path, 0o700) == 0, "The structural fixture permissions must be restored")
        }
        print("PASS real script bundles and unregistered bundle structure")

        // These OS-controlled flags cannot be manufactured on normal user files.
        // Test their exact stat representation rather than altering system state.
        var flagged = stat()
        flagged.st_mode = mode_t(S_IFREG | 0o644)
        for flag in [SF_DATALESS, SF_RESTRICTED, SF_NOUNLINK] {
            flagged.st_flags = UInt32(flag)
            try expect(FileSnapshot(metadata: flagged).isSystemManaged,
                       "Dataless and OS-protected files must require Finder review")
        }
        flagged.st_flags = UInt32(UF_HIDDEN)
        try expect(!FileSnapshot(metadata: flagged).isSystemManaged,
                   "A hidden ordinary user file is not an OS-managed file")
        print("PASS provider-placeholder and system-managed stat flags")

        let locked = try write("locked.txt")
        if chflags(locked.path, UInt32(UF_IMMUTABLE)) == 0 {
            defer { chflags(locked.path, 0) }
            try expect(TrashSafety.pathRestriction(locked, homeDirectory: home) != nil, "Immutable files must be protected")
            try expect(chflags(locked.path, 0) == 0, "Fixture lock must be removable")
            print("PASS immutable file protection")
        } else {
            print("SKIP immutable flag fixture: operating system denied chflags")
        }

        let parentFile = try write("Container/Child/child.txt")
        let parentPlan = try TrashSafety.prepare([await scannedEntry(parentFile)], scanRoot: downloads, homeDirectory: home)
        let oldContainer = downloads.appendingPathComponent("OldContainer")
        try fm.moveItem(at: downloads.appendingPathComponent("Container"), to: oldContainer)
        try fm.createDirectory(at: downloads.appendingPathComponent("Container"), withIntermediateDirectories: true)
        try fm.moveItem(at: oldContainer.appendingPathComponent("Child"), to: downloads.appendingPathComponent("Container/Child"))
        try expect(FileSnapshot.read(at: parentFile) == parentPlan.items[0].entry.snapshot,
                   "Ancestor replacement fixture must leave the file itself unchanged")
        try expect(TrashSafety.validate(parentPlan.items[0], scanRoot: downloads, homeDirectory: home) != nil,
                   "Replaced ancestor must invalidate a previously confirmed path")

        let escapeFile = try write("Original/file.txt")
        let escapePlan = try TrashSafety.prepare([await scannedEntry(escapeFile)], scanRoot: downloads, homeDirectory: home)
        let renamed = downloads.appendingPathComponent("Renamed")
        try fm.moveItem(at: downloads.appendingPathComponent("Original"), to: renamed)
        try fm.createSymbolicLink(at: downloads.appendingPathComponent("Original"), withDestinationURL: renamed)
        try expect(TrashSafety.validate(escapePlan.items[0], scanRoot: downloads, homeDirectory: home) != nil,
                   "A symlink introduced into a parent must invalidate the plan")
        print("PASS ancestor identity replacement and parent symlink replacement")

        // Removing one selected sibling changes its parent's timestamps, which
        // must not falsely invalidate the next unchanged item in a batch.
        let siblingOne = try write("siblings/one.txt")
        let siblingTwo = try write("siblings/two.txt")
        let siblingPlan = try TrashSafety.prepare([await scannedEntry(siblingOne), await scannedEntry(siblingTwo)],
                                                 scanRoot: downloads, homeDirectory: home)
        try fm.moveItem(at: siblingOne, to: fixture.appendingPathComponent("moved-one.txt"))
        try expect(TrashSafety.validate(siblingPlan.items[1], scanRoot: downloads, homeDirectory: home) == nil,
                   "A prior successful sibling move must not invalidate an unchanged second file")
        print("PASS independent validation of later items in a batch")
        print("All trash safety tests passed. No files were moved to Trash.")
    }
}
