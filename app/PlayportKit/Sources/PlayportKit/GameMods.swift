// SPDX-License-Identifier: GPL-3.0-or-later
// Files a person adds to an installed game (a game page's Add files and Run a
// program; the app's GameMods): a translation's archive or folder copied over
// the game's folder, an installer's .exe copied into it. What was added is
// recorded, so that an update or a repair, which may put the store's files
// back, asks first.

import Foundation
import SteamClientKit
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// What a person added to one game.
public struct GameModRecord: Codable, Equatable, Sendable {
    /// Paths under the game's folder, `/`-separated, as they are there.
    public var files: [String]
    /// The programs (.exe) copied into the game's folder to run.
    public var programs: [String]
    public var updatedAt: Date

    public init(files: [String] = [], programs: [String] = [], updatedAt: Date = Date()) {
        self.files = files
        self.programs = programs
        self.updatedAt = updatedAt
    }

    public var isEmpty: Bool { files.isEmpty && programs.isEmpty }

    /// `paths` added to `files`, each once without regard to case, sorted.
    public mutating func add(files paths: [String], at now: Date = Date()) {
        files = Self.merged(files, paths)
        updatedAt = now
    }

    public mutating func add(program name: String, at now: Date = Date()) {
        programs = Self.merged(programs, [name])
        files = Self.merged(files, [name])
        updatedAt = now
    }

    static func merged(_ a: [String], _ b: [String]) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for p in a + b where seen.insert(p.lowercased()).inserted { out.append(p) }
        return out.sorted { $0.lowercased() < $1.lowercased() }
    }
}

/// The records, by title ID, in one JSON file.
public struct GameModStore: Sendable {
    public let url: URL

    public init(url: URL) { self.url = url }

    public func load() -> [String: GameModRecord] {
        guard let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: GameModRecord].self, from: data)) ?? [:]
    }

    public func save(_ records: [String: GameModRecord]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .prettyPrinted]
        try e.encode(records).write(to: url, options: .atomic)
    }
}

extension GameImporter {
    /// Copies `plan` over `dir`, an installed game's folder, replacing what is there. Each path
    /// goes where the game's folder already names it without regard to case (a translation's
    /// `data/text.pak` onto the game's `Data/Text.pak`), as Windows would. A zip's one folder at
    /// the top, or a picked folder, that the game's folder has too is that folder (a picked
    /// `Data`); any other is the translation's wrapper, left out. Returns the paths written, as
    /// they are in `dir`.
    /// `moving`: a folder's files are moved, not copied (one Playport unpacked beside the game).
    public func merge(_ plan: ImportPlan, into dir: URL, moving: Bool = false,
                      progress: (Progress) -> Void = { _ in }) throws -> [String] {
        guard try itemKind(dir) == S_IFDIR else { throw ImportError.refused("the game's folder is not there") }
        if !moving { try checkSpace(toCopy: plan.totalBytes, in: dir) }
        let undo = try ModUndo(in: dir)
        do {
            let paths = try apply(plan, into: dir, moving: moving, undo: undo, progress: progress)
            undo.discard()
            return paths
        } catch {
            try undo.rollback()
            throw error
        }
    }

    private func apply(_ plan: ImportPlan, into dir: URL, moving: Bool, undo: ModUndo,
                       progress: (Progress) -> Void) throws -> [String] {
        var names = CaselessNames()
        var prefix: [String] = []
        let top: String?
        switch plan.source {
        case let .folder(root):
            guard try itemKind(root) == S_IFDIR else { throw ImportError.refused("invalid source folder") }
            if moving {
                var source = stat(), game = stat()
                guard lstat(root.path, &source) == 0, lstat(dir.path, &game) == 0,
                      source.st_dev != game.st_dev || source.st_ino != game.st_ino else {
                    throw ImportError.refused("cannot move a game onto itself")
                }
            }
            top = root.lastPathComponent
        case .zip: top = plan.strippedTop
        }
        // An unpacked installer's folder (moving) is the game's folder's own layout already.
        if !moving, let top, let existing = try names.find(dir, top), existing.isDirectory { prefix = [existing.name] }
        var zip: ZipArchive?
        if case let .zip(u) = plan.source { zip = try ZipArchive(url: u) }
        let byPath = Dictionary((zip?.entries ?? []).map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        var written: [String] = []
        var done: UInt64 = 0
        for (i, f) in plan.files.enumerated() {
            let parts = prefix + f.path.components(separatedBy: "/")
            for part in parts { try WindowsName.check(part) }
            // The folders, each the game's own spelling where it has one.
            var at = dir, rel: [String] = []
            for part in parts.dropLast() {
                if let e = try names.find(at, part) {
                    guard e.isDirectory else { throw ImportError.refused("\((rel + [e.name]).joined(separator: "/")) is a file in the game") }
                    rel.append(e.name)
                    at = at.appendingPathComponent(e.name, isDirectory: true)
                } else {
                    at = at.appendingPathComponent(part, isDirectory: true)
                    try undo.create(at)
                    names.added(at.deletingLastPathComponent(), part, isDirectory: true)
                    rel.append(part)
                }
                guard try itemKind(at) == S_IFDIR else { throw ImportError.refused("invalid game subfolder") }
            }
            let leaf = parts[parts.count - 1]
            var name = leaf
            if let e = try names.find(at, leaf) {
                guard !e.isDirectory else { throw ImportError.refused("\((rel + [e.name]).joined(separator: "/")) is a folder in the game") }
                name = e.name
            }
            let dst = at.appendingPathComponent(name)
            let part = undo.folder.appendingPathComponent("incoming")
            switch plan.source {
            case let .folder(root):
                guard f.from == f.path else {
                    throw ImportError.refused("invalid source folder or path")
                }
                var src = root
                for component in f.from.components(separatedBy: "/").dropLast() {
                    src.appendPathComponent(component, isDirectory: true)
                    guard try itemKind(src) == S_IFDIR else { throw ImportError.refused("invalid folder in \(f.from)") }
                }
                src.appendPathComponent(leaf)
                guard try itemKind(src) == S_IFREG else { throw ImportError.refused("\(f.from) is not a file") }
                if !moving || rename(src.path, part.path) != 0 { try Self.copy(src, part) { _ in } }
            case .zip:
                guard let zip, let e = byPath[f.from] else { throw ImportError.refused("\(f.from) is no longer in the archive") }
                try Self.write(part) { sink in try zip.extract(e) { buf in try sink(buf) } }
            }
            guard InstallFS.fileSize(part) == f.size else {
                throw ClientError.verificationFailed("\(f.path) copied as \(InstallFS.fileSize(part) ?? 0) bytes, not \(f.size)")
            }
            try undo.install(part, at: dst, relative: (rel + [name]).joined(separator: "/"))
            names.added(at, name, isDirectory: false)
            written.append((rel + [name]).joined(separator: "/"))
            done += f.size
            progress(Progress(bytesDone: done, bytesTotal: plan.totalBytes, filesDone: i + 1, filesTotal: plan.files.count))
        }
        return written
    }

    /// Unpacks an Inno Setup installer's files for its folder ({app}) over `dir`, an installed
    /// game's folder, as `merge` puts a folder's: into a hidden folder in `dir` first (on the
    /// game's own drive), then moved into place. Returns the paths written, as they are in `dir`.
    public func unpack(installer: URL, into dir: URL,
                       progress: @escaping (InnoSetup.Progress) -> Void = { _ in }) throws -> [String] {
        let setup: InnoSetup
        do { setup = try InnoSetup(installer) } catch let e as InnoSetupError { throw ImportError.refused(e.description) }
        try checkSpace(toCopy: setup.appFiles.bytes, in: dir)
        guard try itemKind(dir) == S_IFDIR else { throw ImportError.refused("invalid game folder") }
        let stage = dir.appendingPathComponent(".playport-unpack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: stage) }
        do {
            _ = try setup.extract(into: stage, progress: progress)
        } catch let e as InnoSetupError {
            throw ImportError.refused(e.description)
        }
        return try merge(try GameImporter.plan(.folder(stage)), into: dir, moving: true)
    }

    /// Copies a program (`src`, an .exe) into `dir`, the game's folder, to run from there, as
    /// a translation's installer often must. A file of that name already in the folder is
    /// replaced only when `replacing`: a program copied before, not one of the game's.
    /// Returns its name in `dir`.
    public func copyProgram(_ src: URL, into dir: URL, replacing: Bool) throws -> String {
        let name = src.lastPathComponent
        do { try WindowsName.check(name) } catch { throw ImportError.refused("\(error)") }
        guard name.lowercased().hasSuffix(".exe") else { throw ImportError.refused("\(name) is not a Windows program (.exe)") }
        var names = CaselessNames()
        var target = name
        if let e = try names.find(dir, name) {
            guard !e.isDirectory, replacing else { throw ImportError.refused("the game's folder has a \(e.name) of its own") }
            target = e.name
        }
        guard try itemKind(dir) == S_IFDIR, try itemKind(src) == S_IFREG, let size = InstallFS.fileSize(src) else {
            throw ImportError.refused("invalid program or game folder")
        }
        try checkSpace(toCopy: size, in: dir)
        let part = dir.appendingPathComponent(".playport-\(UUID().uuidString).part")
        defer { _ = unlink(part.path) }
        try Self.copy(src, part) { _ in }
        guard InstallFS.fileSize(part) == size else { throw ImportError.refused("incomplete program") }
        let dest = dir.appendingPathComponent(target)
        if let kind = try itemKind(dest), !replacing || kind != S_IFREG {
            throw ImportError.refused("the game's folder has a \(target) of its own")
        }
        guard rename(part.path, dest.path) == 0 else {
            throw ClientError.transport("rename \(target) errno \(errno)")
        }
        return target
    }
}

/// A folder's entries by lowercased name, listed once.
struct CaselessNames {
    struct Entry {
        var name: String
        var isDirectory: Bool
    }

    private var lists: [String: [String: Entry]] = [:]

    mutating func find(_ dir: URL, _ name: String) throws -> Entry? {
        let key = dir.standardizedFileURL.path
        if lists[key] == nil {
            var list: [String: Entry] = [:]
            for n in try FileManager.default.contentsOfDirectory(atPath: dir.path) {
                var st = stat()
                guard lstat(dir.appendingPathComponent(n).path, &st) == 0 else { continue }
                let kind = st.st_mode & S_IFMT
                if kind == S_IFLNK { continue }
                list[n.lowercased()] = Entry(name: n, isDirectory: kind == S_IFDIR)
            }
            lists[key] = list
        }
        return lists[key]?[name.lowercased()]
    }

    mutating func added(_ dir: URL, _ name: String, isDirectory: Bool) {
        lists[dir.standardizedFileURL.path, default: [:]][name.lowercased()] = Entry(name: name, isDirectory: isDirectory)
    }
}

/// Keep the old inode until every rename succeeds. Volumes without hard links
/// need a copy. Recovery files mirror the game layout for manual restoration.
private final class ModUndo {
    let folder: URL
    private var files: [(dest: URL, old: URL?)] = []
    private var directories: [URL] = []
    private let fm = FileManager.default

    init(in game: URL) throws {
        folder = game.appendingPathComponent(".playport-undo-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    func create(_ dir: URL) throws {
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        directories.append(dir)
    }

    func install(_ part: URL, at dest: URL, relative: String) throws {
        var old: URL?
        if let kind = try itemKind(dest) {
            guard kind == S_IFREG else { throw ImportError.refused("\(relative) is not a regular file") }
            let backup = folder.appendingPathComponent("originals").appendingPathComponent(relative)
            try fm.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
            if link(dest.path, backup.path) != 0 { try fm.copyItem(at: dest, to: backup) }
            old = backup
        }
        guard rename(part.path, dest.path) == 0 else { throw ClientError.transport("rename \(relative) errno \(errno)") }
        files.append((dest, old))
    }

    func discard() { try? fm.removeItem(at: folder) }

    func rollback() throws {
        var failed = false
        for (dest, old) in files.reversed() {
            if let old {
                if rename(old.path, dest.path) != 0 { failed = true }
            } else if unlink(dest.path) != 0 && errno != ENOENT { failed = true }
        }
        for dir in directories.reversed() {
            if rmdir(dir.path) != 0 && errno != ENOENT { failed = true }
        }
        guard !failed else {
            throw ImportError.refused("Rollback incomplete. Check the game's folder and recover originals from \(folder.lastPathComponent).")
        }
        discard()
    }
}
