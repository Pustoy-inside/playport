// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit

/// Times come exclusively from the game layer's presented handler, in seconds.
/// The histogram counts intervals, not display ticks or GPU submissions.
struct FrameSample {
    private var bins: [Int: Int] = [:]
    private(set) var seconds = 0.0
    private(set) var intervals = 0
    private var slow50 = 0, slow100 = 0
    private var worst = 0.0

    mutating func add(_ dt: Double) {
        let ms = dt * 1000
        // Approximate percentiles and 1% low: 0.1 ms through 100 ms, then whole milliseconds through the gap cutoff.
        let key = ms < 100 ? Int((ms * 10).rounded()) : Int(ms.rounded()) * 10
        bins[key, default: 0] += 1
        intervals += 1
        seconds += dt
        worst = max(worst, ms)
        if ms >= 50 { slow50 += 1 }
        if ms >= 100 { slow100 += 1 }
    }

    var fps: Double? { seconds > 0 ? Double(intervals) / seconds : nil }

    func metrics() -> [String: Any] {
        let keys = bins.keys.sorted()
        func rank(_ fraction: Double) -> Double? {
            var n = Int(ceil(Double(intervals) * fraction))
            for k in keys {
                n -= bins[k]!
                if n <= 0 { return Double(k) / 10 }
            }
            return nil
        }
        // Reciprocal of the mean of the slowest ceil(1%) intervals.
        var left = (intervals + 99) / 100
        let count = left
        var sum = 0.0
        for k in keys.reversed() where left > 0 {
            let take = min(left, bins[k]!)
            sum += Double(take * k) / 10
            left -= take
        }
        let low = intervals >= 100 && sum > 0 ? Double(count) * 1000 / sum : nil
        return ["intervals": intervals, "measuredSeconds": seconds, "meanFPS": fps as Any,
                "onePercentLowFPS": low as Any, "medianMs": rank(0.5) as Any,
                "p95Ms": rank(0.95) as Any, "p99Ms": rank(0.99) as Any,
                "maxMs": intervals > 0 ? worst as Any : NSNull(),
                "atLeast50Ms": slow50, "atLeast100Ms": slow100]
    }
}

/// One process runs one game. Only the launch worker prepares, checkpoints and finishes.
/// Metal callbacks and UI transitions share the short state lock, never the file writer.
final class GamePerformance: @unchecked Sendable {
    static let shared = GamePerformance()
    private let lock = NSLock()
    private let directory: URL
    private var output: URL?
    private var meta: [String: String] = [:]
    private var active = true, menu = false, running = false
    private var start = 0.0, lastFlush = 0.0, boundary = 0.0
    private var previous: Double?
    private var total = FrameSample(), window = FrameSample()
    // Open the game menu after warm-up, resume, play, then open it again.
    // Keep that segment through Quit without folding the menu delay into it.
    private var segment = FrameSample()
    private var segmentStart = 0.0, segmentEnd = 0.0
    private var frames = 0, invalid = 0, gaps = 0, unshown = 0
    private var events: [String] = []
    private var history: [[String: Any]] = []
    private var discarded = 0, discardedEvents = 0

    init(directory: URL = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("GamePerformance-v1")) {
        self.directory = directory
    }

    // The local lookup key is never included in the exported JSON.
    private func file(_ id: String) -> URL {
        let key = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(key)
    }

    func prepare(id: String?, metadata: [String: String]) {
        output = nil
        guard let id, !id.isEmpty else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = file(id)
            let old = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
                .filter { $0.lastPathComponent.count == 64 && $0.lastPathComponent != url.lastPathComponent }
                .sorted { $0.lastModified > $1.lastModified }
            for item in old.dropFirst(7) { try? fm.removeItem(at: item) }
            try Data(#"{"schema":1,"unavailable":"game not started"}"#.utf8).write(to: url, options: .atomic)
            output = url
            meta = metadata
        } catch { output = nil }
    }

    func attach(id: String, to folder: URL) throws {
        let data = (try? Data(contentsOf: file(id))) ??
            Data(#"{"schema":1,"unavailable":"no cached session for this game","meanFPS":null}"#.utf8)
        try data.write(to: folder.appendingPathComponent("performance.json"), options: .atomic)
    }

    func begin(at time: Double, thermal: String, videoMB: Int? = nil) {
        guard output != nil else { return }
        lock.withLock {
            start = time
            boundary = time
            lastFlush = time
            running = true
            event("launch", time)
            if !active { event("inactive", time) }
            if menu { event("menu", time) }
        }
        meta["thermalAtLaunch"] = thermal
        if let videoMB { meta["plannedVideoMB"] = String(videoMB) }
    }

    private func event(_ label: String, _ time: Double) {
        if events.count == 128 { events.removeFirst(); discardedEvents += 1 }
        events.append("\(Int((time - start) * 1000)) \(label)")
    }

    func transition(active newActive: Bool? = nil, menu newMenu: Bool? = nil, at time: Double) {
        lock.withLock {
            let a = newActive ?? active, m = newMenu ?? menu
            guard a != active || m != menu else { return }
            if running {
                if active != a { event(a ? "active" : "inactive", time) }
                if menu != m { event(m ? "menu" : "resume", time) }
            }
            active = a
            menu = m
            boundary = time
            previous = nil
        }
    }

    func present(_ time: Double) {
        lock.withLock {
            guard running, active, !menu else { return }
            guard time.isFinite, time > 0 else { unshown += 1; return }
            guard time >= boundary, time > (previous ?? 0) else { invalid += 1; return }
            frames += 1
            defer { previous = time }
            guard let prior = previous else {
                segment = FrameSample()
                segmentStart = time
                segmentEnd = time
                event("firstPresent", time)
                return
            }
            let dt = time - prior
            guard dt <= 5 else {
                segment = FrameSample()
                segmentStart = time
                segmentEnd = time
                gaps += 1
                event("gapOver5s", time)
                return
            }
            total.add(dt)
            window.add(dt)
            segment.add(dt)
            segmentEnd = time
        }
    }

    func checkpoint(at time: Double, thermal: String, finished: Bool = false) {
        guard let output, finished || time - lastFlush >= 10 else { return }
        var report: [String: Any] = [:]
        var all = FrameSample(), recent = FrameSample(), uninterrupted = FrameSample()
        lock.withLock {
            guard running else { return }
            if finished { running = false; event("end", time) }
            all = total
            recent = window
            uninterrupted = segment
            window = FrameSample()
            report = ["schema": 1, "configuration": meta, "finished": finished,
                      "elapsedSeconds": time - start, "presentedFrames": frames,
                      "lastSegmentStartSecond": frames > 0 ? (segmentStart - start) as Any : NSNull(),
                      "lastSegmentEndSecond": frames > 0 ? (segmentEnd - start) as Any : NSNull(),
                      "notPresentedCallbacks": unshown, "outOfOrderOrStale": invalid,
                      "gapsOver5s": gaps, "eventsElapsedMs": events, "olderEvents": discardedEvents,
                      "droppedFrames": NSNull(), "dropReason": "no submitted frame counter",
                      "source": "game drawable presentedTime; intervals, not input latency",
                      "onePercentLowRequiresIntervals": 100]
        }
        guard !report.isEmpty else { return }
        var row = recent.metrics()
        row["fromSecond"] = lastFlush - start
        row["toSecond"] = time - start
        row["thermalAtEnd"] = thermal
        history.append(row)
        if history.count > 180 { history.removeFirst(); discarded += 1 }
        lastFlush = time
        let rates = history.compactMap { row -> Double? in
            guard let duration = row["measuredSeconds"] as? Double, duration >= 9 else { return nil }
            return row["meanFPS"] as? Double
        }.sorted()
        let n = rates.count
        report["medianRecentWindowFPS"] = n == 0 ? NSNull() as Any : (rates[(n-1)/2] + rates[n/2]) / 2
        report["olderWindows"] = discarded
        report["windows"] = history
        report["overall"] = all.metrics()
        report["lastActiveSegment"] = uninterrupted.metrics()
        report["intervalPolicy"] = "exclude inactive, menu, gaps >5s; histogram 0.1ms then 1ms above 100ms"
        if all.intervals == 0 { report["unavailable"] = "no continuous pair of displayed game frames" }
        do {
            try JSONSerialization.data(withJSONObject: report).write(to: output, options: .atomic)
        } catch { return } // A previous atomic checkpoint remains readable.
    }
}

private extension URL {
    var lastModified: Date {
        (try? resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
    }
}

extension GamePerformance {
    /// Build inputs only. Never copy free-form configuration, arguments or paths.
    static func components(_ record: Data?) -> [String: String] {
        guard let record else { return ["componentHashes": "manifest unavailable"] }
        let names = ["lib/libdxmt_combined.a": "dxmtArchive", "lib/libntdll_unix.a": "wineUnix",
                     "Runtime/arm64ec-windows/xtajit64.dll": "fex",
                     "Runtime/arm64ec-windows/d3d11.dll": "dxmtD3D11",
                     "Runtime/vulkan/arm64ec-windows/d3d11.dll": "dxvkD3D11",
                     "Runtime/vulkan/arm64ec-windows/dxgi.dll": "dxvkDXGI"]
        var result = ["manifestSHA256": SHA256.hash(data: record).map { String(format: "%02x", $0) }.joined()]
        for (path, label) in names {
            let marker = Data(("\t" + path + "\t").utf8)
            guard let match = record.range(of: marker),
                  let end = record[match.upperBound...].firstIndex(of: 9) else { continue }
            let hash = record[(end + 1)...].prefix(64)
            guard hash.count == 64, hash.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { continue }
            result[label + "SHA256"] = String(decoding: hash, as: UTF8.self)
        }
        return result
    }
}
