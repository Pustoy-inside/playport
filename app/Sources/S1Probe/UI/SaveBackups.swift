// SPDX-License-Identifier: GPL-3.0-or-later
// Dishnur: a copy of every played Steam game's saves in a folder the player
// picks in Files (Settings › Downloads › Save backups). Playport keeps a
// bookmark to it. After a game is played (at the next start of Playport, and
// once Steam is signed in), its saves are copied to <folder>/<game>/
// (PlayportKit SaveBackupLayout): its Steam Cloud files, as Steam's rules
// for it name them, and the Steam emulator's folder for it. Each backup
// replaces the files the last one left; nothing is deleted from the folder.

import Combine
import Foundation
import PlayportKit
import SteamClientKit

@MainActor
final class SaveBackups: ObservableObject {
    static let shared = SaveBackups()

    static let bookmarkKey = "saves.backup.bookmark"
    /// When each title (by ID) was last backed up.
    static let stampsKey = "saves.backup.stamps"
    /// Settings' Choose the folder: the shell opens the Files picker (AppShell).
    static let requests = PassthroughSubject<Void, Never>()

    /// The picked folder's name; nil when none is picked.
    @Published private(set) var name: String?
    @Published private(set) var running = false
    /// What the last backup did, for Settings.
    @Published private(set) var last: String?

    private static func log(_ line: String) { SteamUILog.logger.info("save-backup", line) }

    private var selection = UUID()

    private init() {
        if let url = Self.resolve() { name = url.lastPathComponent }
    }

    private static func resolve() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale) else { return nil }
        if stale, let fresh = try? url.bookmarkData() { UserDefaults.standard.set(fresh, forKey: bookmarkKey) }
        return url
    }

    /// What the Files picker returned for Choose the folder.
    func picked(_ url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            UserDefaults.standard.set(try url.bookmarkData(), forKey: Self.bookmarkKey)
            UserDefaults.standard.removeObject(forKey: Self.stampsKey)
            selection = UUID()
            name = url.lastPathComponent
            Self.log("folder chosen: \(url.lastPathComponent)")
        } catch {
            Self.log("\(url.lastPathComponent): no bookmark: \(error)")
        }
        Task { await backUpPlayed() }
    }

    /// The folder is let go; the backups in it stay.
    func forget() {
        UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
        UserDefaults.standard.removeObject(forKey: Self.stampsKey)
        selection = UUID()
        name = nil
        last = nil
        Self.log("folder forgotten")
    }

    private static var stamps: [String: Double] {
        get { UserDefaults.standard.dictionary(forKey: stampsKey) as? [String: Double] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: stampsKey) }
    }

    /// Every Steam game played since its last backup; `all` backs up every played one (Back up now).
    func backUpPlayed(all: Bool = false) async {
        guard name != nil, !running else { return }
        let due = LibraryModel.shared.catalog.titles.filter { t in
            t.store == .steam && t.appID != nil && t.lastPlayed != nil
                && (all || SaveBackupLayout.due(lastPlayed: t.lastPlayed,
                                                lastBackup: Self.stamps[t.id].map { Date(timeIntervalSince1970: $0) }))
        }
        guard !due.isEmpty else { return }
        guard let root = Self.resolve() else { last = "The folder cannot be found"; return }
        let access = root.startAccessingSecurityScopedResource()
        defer { if access { root.stopAccessingSecurityScopedResource() } }
        running = true
        defer { running = false }
        let current = selection
        var games = 0, files = 0, incomplete = 0
        for t in due {
            guard let app = t.appID else { continue }
            let cloud = await SteamAccountModel.current?.service.saveFiles(
                appID: app, roots: LibraryModel.cloudRoots(appID: app, installDir: t.installDir))
            guard current == selection else { return }
            let result = SaveBackup.run(game: t.displayName ?? t.name, root: root, cloud: cloud,
                                        emulator: EmulatorStats.folder(LibraryModel.emulatorSaves, appID: app))
            Self.log("\(t.name): \(result.copied) copied, \(result.failures) failed")
            files += result.copied
            guard result.complete else { incomplete += 1; continue }
            Self.stamps[t.id] = Date().timeIntervalSince1970
            games += 1
        }
        let status = incomplete == 0 ? "" : (files == 0 && games == 0 ? "Backup failed · " : "Partial backup · ")
        last = status + "\(games) game\(games == 1 ? "" : "s"), \(files) file\(files == 1 ? "" : "s") · "
            + Date().formatted(date: .abbreviated, time: .shortened)
    }
}
