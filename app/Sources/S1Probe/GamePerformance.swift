// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import CryptoKit
import QuartzCore
#if os(iOS)
import HostIO
#endif

/// Process counters, sampled outside the render callback. CPU seconds can
/// exceed wall seconds when more than one core is working.
struct ProcessSample: Sendable {
    let time: Double
    let footprint, available: UInt64?
    let user, system: Double?
    let thermal: String

    static func read() -> Self {
        var footprint: UInt64?, available: UInt64?
        #if os(iOS)
        var memory = host_memory()
        if host_memory_read(&memory) == 0 { footprint = memory.footprint }
        if memory.available > 0 { available = memory.available }
        #endif
        var usage = rusage()
        let valid = getrusage(RUSAGE_SELF, &usage) == 0
        func cpu(_ t: timeval) -> Double? {
            valid ? Double(t.tv_sec) + Double(t.tv_usec) / 1e6 : nil
        }
        let state: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: state = "nominal"
        case .fair: state = "fair"
        case .serious: state = "serious"
        case .critical: state = "critical"
        @unknown default: state = "unavailable"
        }
        return Self(time: CACurrentMediaTime(), footprint: footprint, available: available,
                    user: cpu(usage.ru_utime), system: cpu(usage.ru_stime), thermal: state)
    }

    func metrics(since prior: Self, start: Double) -> [String: Any] {
        let wall = time - prior.time
        func delta(_ current: Double?, _ old: Double?) -> Double? {
            guard wall > 0, let current, let old, current >= old else { return nil }
            return current - old
        }
        return ["fromSecond": prior.time - start, "toSecond": time - start,
                "wallSeconds": wall > 0 ? wall as Any : NSNull(),
                "physFootprintBytes": footprint as Any, "processAvailableBytes": available as Any,
                "thermal": thermal, "userCPUSeconds": user as Any, "systemCPUSeconds": system as Any,
                "deltaUserCPUSeconds": delta(user, prior.user) as Any,
                "deltaSystemCPUSeconds": delta(system, prior.system) as Any]
    }
}

/// Times come exclusively from the game layer's presented handler, in seconds.
/// The histogram counts intervals, not display ticks or GPU submissions.
struct FrameSample {
    private var bins: [Int: Int] = [:]
    private(set) var seconds = 0.0
    private(set) var intervals = 0
    private var slow50 = 0, slow100 = 0
    private var longSeconds = 0.0
    private var worst = 0.0

    mutating func add(_ dt: Double) {
        let ms = dt * 1000
        // Approximate percentiles and 1% low: 0.1 ms through 100 ms, then whole milliseconds, with one overflow bin.
        if dt >= 5 { longSeconds += dt }
        let key = dt >= 5 ? 50001 : ms < 100 ? Int((ms * 10).rounded()) : Int(ms.rounded()) * 10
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
                if n <= 0 {
                    if k == 50001 { return bins[k] == 1 ? worst : nil }
                    return Double(k) / 10
                }
            }
            return nil
        }
        // Reciprocal of the mean of the slowest ceil(1%) intervals.
        var left = (intervals + 99) / 100
        let count = left
        var sum = 0.0
        for k in keys.reversed() where left > 0 {
            let take = min(left, bins[k]!)
            if k == 50001 {
                sum += take == bins[k] ? longSeconds * 1000 : take == 1 ? worst : .infinity
            } else {
                sum += Double(take * k) / 10
            }
            left -= take
        }
        let low = intervals >= 100 && sum.isFinite && sum > 0 ? Double(count) * 1000 / sum : nil
        return ["atLeast5s": bins[50001, default: 0], "longFreezeSeconds": longSeconds,
                "intervals": intervals, "measuredSeconds": seconds, "meanFPS": fps as Any,
                "onePercentLowFPS": low as Any, "medianMs": rank(0.5) as Any,
                "p95Ms": rank(0.95) as Any, "p99Ms": rank(0.99) as Any,
                "maxMs": intervals > 0 ? worst as Any : NSNull(),
                "atLeast50Ms": slow50, "atLeast100Ms": slow100]
    }
}

/// A pre-pool refusal can retry. Only the launch worker prepares, checkpoints and finishes.
/// The serial writer also saves closed segments asynchronously on menu entry.
/// Metal callbacks and UI transitions share the short state lock, never the file writer.
final class GamePerformance: @unchecked Sendable {
    static let shared = GamePerformance()
    private let lock = NSLock()
    private let writer = DispatchQueue(label: "game.performance.writer", qos: .utility)
    private var generation = 0
    var drawableGeneration: Int { lock.withLock { generation } }
    private var tail = 0.0
    private let directory: URL
    private let sample: @Sendable () -> ProcessSample
    private var previousSample: ProcessSample?
    private var olderRuns: [Data] = []
    static let maxRuns = 6
    static let maxBytes = 1024 * 1024
    private static let maxRunBytes = 256 * 1024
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
        .appendingPathComponent("GamePerformance-v1"),
         sample: @escaping @Sendable () -> ProcessSample = { ProcessSample.read() }) {
        self.sample = sample
        self.directory = directory
    }

    // The local lookup key is never included in the exported JSON.
    private func file(_ id: String) -> URL {
        let key = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(key)
    }

    func prepare(id: String?, metadata: [String: String]) {
        // The nonescaping sync overload embeds an absolute Swift source path
        // in the escape check at -Onone, even with -file-prefix-map.
        writer.sync(execute: DispatchWorkItem { self.reset(id: id, metadata: metadata) })
    }

    private func reset(id: String?, metadata: [String: String]) {
        lock.withLock {
            generation += 1
            running = false
            menu = false
            previous = nil
            total = FrameSample()
            window = FrameSample()
            segment = FrameSample()
            frames = 0
            invalid = 0
            gaps = 0
            unshown = 0
            tail = 0
            events = []
            discardedEvents = 0
        }
        previousSample = nil
        olderRuns = []
        history = []
        discarded = 0
        output = nil
        guard let id, !id.isEmpty else { return }
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = file(id)
            let old = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])
                .filter { $0.lastPathComponent.count == 64 && $0.lastPathComponent != url.lastPathComponent }
                .sorted { $0.lastModified > $1.lastModified }
            olderRuns = Array(Self.load(url).suffix(Self.maxRuns - 1))
            let initial = Data(#"{"schema":1,"finished":false,"unavailable":"no checkpoint yet"}"#.utf8)
            try persist(initial, to: url)
            for item in old.dropFirst(7) { try? fm.removeItem(at: item) }
            output = url
            meta = metadata
        } catch { output = nil }
    }

    // Store one atomic snapshot per game, oldest first. The last slot is
    // replaced at every flush, rotated only at prepare (including after a crash).
    // Bound reads before decoding. A v1 single report becomes the first slot.
    private static func load(_ url: URL) -> [Data] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard let bytes = try? handle.read(upToCount: maxBytes + 1), bytes.count <= maxBytes,
              let obj = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return [] }
        let runs: [[String: Any]]
        if obj["historySchema"] as? Int == 1, let list = obj["runs"] as? [[String: Any]] {
            runs = list
        } else { runs = [obj] }
        return runs.suffix(maxRuns).compactMap { run in
            guard run["schema"] as? Int == 1, run["finished"] is Bool,
                  (run["overall"] is [String: Any] && run["windows"] is [[String: Any]]) ||
                  run["unavailable"] as? String == "no checkpoint yet",
                  let data = try? JSONSerialization.data(withJSONObject: run),
                  data.count <= maxRunBytes else { return nil }
            return data
        }
    }

    private static func archive(_ runs: [Data]) -> Data {
        var data = Data(#"{"historySchema":1,"runs":["#.utf8)
        for (i, run) in runs.enumerated() {
            if i > 0 { data.append(44) }
            data.append(run)
        }
        data.append(contentsOf: "]}".utf8)
        return data
    }

    private func persist(_ latest: Data, to url: URL) throws {
        guard latest.count <= Self.maxRunBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        while olderRuns.reduce(latest.count + 64, { $0 + $1.count }) > Self.maxBytes {
            olderRuns.removeFirst()
        }
        try Self.archive(olderRuns + [latest]).write(to: url, options: .atomic)
    }

    func attach(id: String, to folder: URL) throws {
        // One open file gives both attachments the same generation during a flush.
        let runs = Self.load(file(id))
        let data = runs.last ??
            Data(#"{"schema":1,"unavailable":"no cached session for this game","meanFPS":null}"#.utf8)
        try data.write(to: folder.appendingPathComponent("performance.json"), options: .atomic)
        let archive = Self.archive(runs)
        if archive.count <= Self.maxBytes {
            try archive.write(to: folder.appendingPathComponent("performance-history.json"), options: .atomic)
        }
    }

    func begin(at time: Double, thermal: String, videoMB: Int? = nil) {
        guard output != nil else { return }
        previousSample = sample()
        meta["thermalAtLaunch"] = thermal
        if let videoMB { meta["plannedVideoMB"] = String(videoMB) }
        lock.withLock {
            start = time
            boundary = time
            lastFlush = time
            generation += 1
            running = true
            event("launch", time)
            if !active { event("inactive", time) }
            if menu { event("menu", time) }
        }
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
                if let previous { tail = max(0, time - previous) }
                if m && !menu && previous != nil {
                    let token = generation
                    writer.async { [self] in
                        guard lock.withLock({ generation == token }) else { return }
                        flush(at: time, thermal: nil, finished: false, force: true)
                    }
                }
                if active != a { event(a ? "active" : "inactive", time) }
                if menu != m { event(m ? "menu" : "resume", time) }
            }
            active = a
            menu = m
            boundary = time
            previous = nil
        }
    }

    func present(_ time: Double, token: Int? = nil) {
        lock.withLock {
            guard running, active, !menu, token == nil || token == generation else { return }
            guard time.isFinite, time > 0 else { unshown += 1; return }
            guard time >= boundary, time > (previous ?? 0) else { invalid += 1; return }
            frames += 1
            defer { previous = time }
            guard let prior = previous else {
                segment = FrameSample()
                tail = 0
                segmentStart = time
                segmentEnd = time
                event("firstPresent", time)
                return
            }
            let dt = time - prior
            if dt >= 5 {
                gaps += 1
                event("freezeAtLeast5s", time)
            }
            total.add(dt)
            window.add(dt)
            segment.add(dt)
            segmentEnd = time
        }
    }

    func checkpoint(at time: Double, thermal: String, finished: Bool = false) {
        writer.sync(execute: DispatchWorkItem {
            self.flush(at: time, thermal: thermal, finished: finished, force: false)
        })
    }

    private func flush(at time: Double, thermal: String?, finished: Bool, force: Bool) {
        guard let output, time >= lastFlush, finished || force || time - lastFlush >= 10 else { return }
        var report: [String: Any] = [:]
        var all = FrameSample(), recent = FrameSample(), uninterrupted = FrameSample()
        lock.withLock {
            guard running else { return }
            let trailing = previous.map { max(0, time - $0) } ?? tail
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
                      "activeFreezesAtLeast5s": gaps,
                      "lastSegmentUnpairedTailMs": trailing * 1000,
                      "lastSegmentIncomplete": segment.intervals == 0 || trailing >= 0.1,
                      "tailAtLeast5s": trailing >= 5, "eventsElapsedMs": events, "olderEvents": discardedEvents,
                      "droppedFrames": NSNull(), "dropReason": "no submitted frame counter",
                      "source": "game drawable presentedTime; intervals, not input latency",
                      "onePercentLowRequiresIntervals": 100]
        }
        guard !report.isEmpty else { return }
        let current = sample()
        var row = recent.metrics()
        if let prior = previousSample {
            row["process"] = current.metrics(since: prior, start: start)
        }
        previousSample = current
        row["fromSecond"] = lastFlush - start
        row["toSecond"] = time - start
        row["thermalAtEnd"] = thermal ?? "unavailable"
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
        report["intervalPolicy"] = "exclude inactive/menu; active stalls included; unpaired tail separate; histogram 0.1ms then 1ms; unresolved >=5s ranks null"
        if all.intervals == 0 { report["unavailable"] = "no continuous pair of displayed game frames" }
        do {
            try persist(JSONSerialization.data(withJSONObject: report), to: output)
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
