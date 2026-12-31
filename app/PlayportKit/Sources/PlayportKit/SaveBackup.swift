// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Missing and unreadable are different. Never follow a link at the inspected component.
func itemKind(_ url: URL) throws -> mode_t? {
    var info = stat()
    if lstat(url.path, &info) == 0 { return info.st_mode & S_IFMT }
    if errno == ENOENT { return nil }
    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}

public struct SaveBackup {
    public private(set) var copied = 0
    public private(set) var failures = 0
    public var complete: Bool { failures == 0 }

    /// A missing rules list is retryable. An empty one is a valid emulator-only game.
    public static func run(game: String, root: URL, cloud: [String: URL]?, emulator: URL) -> SaveBackup {
        var result = SaveBackup()
        let folder = root.appendingPathComponent(SaveBackupLayout.folderName(game), isDirectory: true)
        for (name, src) in (cloud ?? [:]).sorted(by: { $0.key < $1.key }) {
            guard let path = SaveBackupLayout.path(forCloudName: name) else { result.failures += 1; continue }
            result.copy(src, under: folder, path: path)
        }
        if cloud == nil { result.failures += 1 }
        do {
            if try itemKind(emulator) != nil {
                try result.walk(emulator, under: folder, path: SaveBackupLayout.emulatorFolder)
            }
        } catch { result.failures += 1 }
        return result
    }

    private mutating func walk(_ dir: URL, under folder: URL, path: String) throws {
        guard try itemKind(dir) == S_IFDIR else { throw CocoaError(.fileReadUnknown) }
        for name in try FileManager.default.contentsOfDirectory(atPath: dir.path) {
            let src = dir.appendingPathComponent(name)
            let rel = path + "/" + name
            do {
                if try itemKind(src) == S_IFDIR {
                    try walk(src, under: folder, path: rel)
                } else {
                    copy(src, under: folder, path: rel)
                }
            } catch { failures += 1 }
        }
    }

    private mutating func copy(_ src: URL, under folder: URL, path: String) {
        do {
            let fm = FileManager.default
            guard try itemKind(src) == S_IFREG else { throw CocoaError(.fileReadUnknown) }
            var dir = folder
            let parts = path.components(separatedBy: "/")
            for component in [""] + parts.dropLast() {
                if !component.isEmpty { dir.appendPathComponent(component, isDirectory: true) }
                if try itemKind(dir) == nil { try fm.createDirectory(at: dir, withIntermediateDirectories: false) }
                guard try itemKind(dir) == S_IFDIR else { throw CocoaError(.fileWriteUnknown) }
            }
            try Self.replace(src, at: dir.appendingPathComponent(parts.last!), copy: fm.copyItem(at:to:))
            copied += 1
        } catch { failures += 1 }
    }

    static func replace(_ src: URL, at dest: URL, copy: (URL, URL) throws -> Void) throws {
        if let kind = try itemKind(dest), kind != S_IFREG { throw CocoaError(.fileWriteUnknown) }
        let part = dest.deletingLastPathComponent().appendingPathComponent(".playport-\(UUID().uuidString).part")
        defer { _ = unlink(part.path) }
        try copy(src, part)
        guard try itemKind(part) == S_IFREG, rename(part.path, dest.path) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
