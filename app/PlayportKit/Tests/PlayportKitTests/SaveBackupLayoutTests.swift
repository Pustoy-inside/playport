// SPDX-License-Identifier: GPL-3.0-or-later
import XCTest
@testable import PlayportKit

final class SaveBackupLayoutTests: XCTestCase {
    func testTheGamesFolderIsItsNameAsFilesShowsOne() {
        XCTAssertEqual(SaveBackupLayout.folderName("Trails in the Sky 1st Chapter"), "Trails in the Sky 1st Chapter")
        XCTAssertEqual(SaveBackupLayout.folderName("Ni no Kuni II: Revenant Kingdom"), "Ni no Kuni II- Revenant Kingdom")
        XCTAssertEqual(SaveBackupLayout.folderName("A/B\\C"), "A-B-C")
        XCTAssertEqual(SaveBackupLayout.folderName("..hidden"), "hidden")
        XCTAssertEqual(SaveBackupLayout.folderName("  "), "Game")
    }

    func testCloudNamesGoUnderTheirRoot() {
        XCTAssertEqual(SaveBackupLayout.path(forCloudName: "%WinAppDataLocalLow%Team Cherry/Hollow Knight/user1.dat"),
                       "WinAppDataLocalLow/Team Cherry/Hollow Knight/user1.dat")
        XCTAssertEqual(SaveBackupLayout.path(forCloudName: "save/slot1.sav"), "Steam Cloud/save/slot1.sav")
        XCTAssertEqual(SaveBackupLayout.path(forCloudName: "%GameInstall%saves\\a.sav"), "GameInstall/saves/a.sav")
        XCTAssertNil(SaveBackupLayout.path(forCloudName: "%WinMyDocuments%../../etc"))
        XCTAssertNil(SaveBackupLayout.path(forCloudName: "%WinMyDocuments%"))
    }

    func testAGameIsDueWhenPlayedSinceItsLastBackup() {
        let t = Date(timeIntervalSince1970: 1_000_000)
        XCTAssertFalse(SaveBackupLayout.due(lastPlayed: nil, lastBackup: nil))
        XCTAssertTrue(SaveBackupLayout.due(lastPlayed: t, lastBackup: nil))
        XCTAssertTrue(SaveBackupLayout.due(lastPlayed: t, lastBackup: t.addingTimeInterval(-1)))
        XCTAssertFalse(SaveBackupLayout.due(lastPlayed: t, lastBackup: t))
    }
}

extension SaveBackupLayoutTests {
    func testUnsafeRoot() {
        XCTAssertNil(SaveBackupLayout.path(forCloudName: "%..%save"))
        XCTAssertNil(SaveBackupLayout.path(forCloudName: "%x/../../x%save"))
    }
}

extension SaveBackupLayoutTests {
    func testPartialBackupKeepsOldFileUntilRetrySucceeds() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let dir = root.appendingPathComponent("Game/Steam Cloud")
        let dest = dir.appendingPathComponent("slot")
        let source = root.appendingPathComponent("source")
        let emulator = root.appendingPathComponent("emu")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try fm.createDirectory(at: emulator, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: dest)
        try Data("other".utf8).write(to: emulator.appendingPathComponent("file"))
        func run() -> SaveBackup {
            SaveBackup.run(game: "Game", root: root, cloud: ["slot": source], emulator: emulator)
        }
        let partial = run()
        XCTAssertFalse(partial.complete)
        XCTAssertEqual(partial.copied, 1)
        XCTAssertEqual(try Data(contentsOf: dest), Data("old".utf8))
        try Data("new".utf8).write(to: source)
        XCTAssertThrowsError(try SaveBackup.replace(source, at: dest) { _, part in
            try Data("truncated".utf8).write(to: part)
            throw CocoaError(.fileWriteOutOfSpace)
        })
        XCTAssertEqual(try Data(contentsOf: dest), Data("old".utf8))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path), ["slot"])
        for _ in 0..<2 {
            let result = run()
            XCTAssertTrue(result.complete)
            XCTAssertEqual(result.copied, 2)
            XCTAssertEqual(try Data(contentsOf: dest), Data("new".utf8))
            XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path), ["slot"])
        }
        XCTAssertFalse(SaveBackup.run(game: "Game", root: root, cloud: nil, emulator: emulator).complete)
        try fm.createSymbolicLink(at: dir.appendingPathComponent("link"), withDestinationURL: root)
        let bad = SaveBackup.run(game: "Game", root: root, cloud: ["link/escaped": source, "%..%save": source],
                                 emulator: root.appendingPathComponent("missing"))
        XCTAssertEqual(bad.failures, 2)
        XCTAssertEqual(bad.copied, 0)
        XCTAssertFalse(fm.fileExists(atPath: root.appendingPathComponent("escaped").path))
    }
}
