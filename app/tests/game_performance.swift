// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

@main struct GamePerformanceChecks {
    typealias Object = [String: Any]
    static func near(_ a: Any?, _ b: Double) {
        precondition(abs((a as! Double) - b) < 0.0001)
    }

    private final class Samples: @unchecked Sendable {
        private let lock = NSLock()
        private var index = 0
        func next() -> ProcessSample {
            lock.withLock {
                defer { index += 1 }
                let i = index
                return ProcessSample(time: 100 + Double(i) * 10.25,
                                     footprint: [100, 150, 220, 220, nil][i],
                                     available: [500, 450, 380, 380, nil][i],
                                     user: i == 4 ? nil : Double(i) * 12,
                                     system: Double(i), thermal: i < 3 ? "nominal" : "fair")
            }
        }
    }

    // Keep the count below the retention limit. Only the byte guard can evict
    // the oldest valid run here. Padding models a future optional metric.
    private static func byteCap(_ root: URL) throws {
        let fm = FileManager.default
        let base = root.appendingPathComponent(UUID().uuidString)
        let cache = base.appendingPathComponent("cache")
        defer { try? fm.removeItem(at: base) }
        let recorder = GamePerformance(directory: cache)
        let key = "byte-cap"
        recorder.prepare(id: key, metadata: [:])
        recorder.begin(at: 1, thermal: "nominal")
        recorder.present(2)
        recorder.present(3)
        recorder.checkpoint(at: 4, thermal: "nominal", finished: true)
        try recorder.attach(id: key, to: base)
        let file = try fm.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)[0]
        let latest = base.appendingPathComponent("performance.json")
        let history = base.appendingPathComponent("performance-history.json")
        var seed = try JSONSerialization.jsonObject(with: Data(contentsOf: latest)) as! Object
        seed["padding"] = ""
        let size = try JSONSerialization.data(withJSONObject: seed).count
        let target = GamePerformance.maxBytes / 5 - 160
        seed["padding"] = String(repeating: "x", count: target - size)
        var runs = [Object]()
        for index in 1...5 {
            seed["fixtureIndex"] = index
            runs.append(seed)
        }
        let valid = try JSONSerialization.data(withJSONObject: ["historySchema": 1, "runs": runs])
        precondition(valid.count < GamePerformance.maxBytes && valid.count + size > GamePerformance.maxBytes)
        try valid.write(to: file, options: .atomic)
        func snapshots() throws -> [Object] {
            try recorder.attach(id: key, to: base)
            let data = try Data(contentsOf: history)
            let disk = try Data(contentsOf: file)
            precondition(data.count <= GamePerformance.maxBytes && disk.count <= GamePerformance.maxBytes)
            return (try JSONSerialization.jsonObject(with: data) as! Object)["runs"] as! [Object]
        }
        let before = try snapshots()
        precondition(before.count == 5)
        recorder.prepare(id: key, metadata: [:])
        let first = try snapshots()
        precondition(first.count == 6)
        recorder.begin(at: 10, thermal: "nominal")
        recorder.present(11)
        recorder.present(12)
        recorder.checkpoint(at: 13, thermal: "nominal", finished: true)
        let after = try snapshots()
        precondition(after.count == 5 && after.compactMap { $0["fixtureIndex"] as? Int } == [2,3,4,5])
        precondition(after.last?["finished"] as? Bool == true)
        print("PASS byte cap: 5 valid runs + placeholder, then 4 retained + current")
    }

    private static func historyChecks(_ root: URL) throws {
        let fm = FileManager.default
        let base = root.appendingPathComponent(UUID().uuidString)
        let cache = base.appendingPathComponent("cache")
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: base) }
        let id = "private-fixture"
        let fixture = Samples()
        let first = GamePerformance(directory: cache, sample: fixture.next)
        func load(_ key: String) throws -> [Object] {
            try first.attach(id: key, to: base)
            let data = try Data(contentsOf: base.appendingPathComponent("performance-history.json"))
            precondition(data.count <= GamePerformance.maxBytes)
            precondition(!String(decoding: data, as: UTF8.self).contains(id))
            let archive = try JSONSerialization.jsonObject(with: data) as! Object
            precondition(archive["historySchema"] as? Int == 1)
            return archive["runs"] as! [Object]
        }
        first.prepare(id: id, metadata: ["backend": "dxmt"])
        first.begin(at: 100, thermal: "nominal")
        for i in 1...4 {
            first.present(100 + Double(i))
            first.checkpoint(at: 100 + Double(i) * 10, thermal: "nominal")
        }
        let initial = try load(id)
        precondition(initial.count == 1 && initial[0]["finished"] as? Bool == false)
        let rows = initial[0]["windows"] as! [Object]
        let stats = rows.map { $0["process"] as! Object }
        for i in 0..<4 {
            near(rows[i]["fromSecond"], Double(i) * 10)
            near(stats[i]["fromSecond"], Double(i) * 10.25)
            near(stats[i]["toSecond"], Double(i+1) * 10.25)
            near(stats[i]["wallSeconds"], 10.25)
            near(stats[i]["deltaSystemCPUSeconds"], 1)
        }
        near(stats[0]["deltaUserCPUSeconds"], 12)
        near(stats[0]["physFootprintBytes"], 150)
        near(stats[1]["physFootprintBytes"], 220)
        near(stats[2]["physFootprintBytes"], 220)
        near(stats[2]["processAvailableBytes"], 380)
        precondition(stats[2]["thermal"] as? String == "fair")
        for key in ["physFootprintBytes", "processAvailableBytes", "deltaUserCPUSeconds", "userCPUSeconds"] {
            precondition(stats[3][key] is NSNull)
        }
        let files = try fm.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)
        precondition(files.count == 1 && files[0].lastPathComponent.count == 64)
        let file = files[0]
        // Recreate a v1 single-file cache left by the installed release.
        let legacy = try Data(contentsOf: base.appendingPathComponent("performance.json"))
        try legacy.write(to: file, options: .atomic)
        let next = GamePerformance(directory: cache)
        func run(_ key: String, _ n: Int, finished: Bool = true) {
            next.prepare(id: key, metadata: [:])
            next.begin(at: 1, thermal: "nominal")
            for i in 1...n { next.present(1 + Double(i)/60) }
            next.checkpoint(at: 12, thermal: "nominal", finished: finished)
        }
        run(id, 2)
        let migrated = try load(id)
        precondition(migrated.count == 2 && migrated[0]["finished"] as? Bool == false)
        run(id, 3, finished: false)
        run(id, 4)
        let restarted = try load(id)
        precondition(restarted.map { $0["finished"] as! Bool } == [false,true,false,true])
        run("other", 20)
        for i in 5...12 { run(id, i) }
        let kept = try load(id)
        precondition(kept.map { $0["presentedFrames"] as! Int } == Array(7...12))
        let other = try load("other")
        precondition(other.count == 1 && other[0]["presentedFrames"] as? Int == 20)
        for bad in [Data("{".utf8), Data("[]".utf8), Data(repeating: 32, count: GamePerformance.maxBytes + 1)] {
            try bad.write(to: file, options: .atomic)
            let rejected = try load(id)
            precondition(rejected.isEmpty)
        }
        run(id, 3)
        let prior = try Data(contentsOf: file)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: cache.path)
        next.prepare(id: id, metadata: [:])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cache.path)
        let afterFailure = try Data(contentsOf: file)
        precondition(prior == afterFailure)
        next.prepare(id: id, metadata: [:])
        next.begin(at: 1, thermal: "nominal")
        DispatchQueue.concurrentPerform(iterations: 2) { worker in
            for i in 1...30 {
                if worker == 0 {
                    next.present(Double(i))
                    next.checkpoint(at: 1 + Double(i) * 10, thermal: "fair")
                } else {
                    try! next.attach(id: id, to: base)
                    let latest = try! Data(contentsOf: base.appendingPathComponent("performance.json"))
                    let bytes = try! Data(contentsOf: base.appendingPathComponent("performance-history.json"))
                    let archive = try! JSONSerialization.jsonObject(with: bytes) as! Object
                    let last = (archive["runs"] as! [Object]).last!
                    let single = try! JSONSerialization.jsonObject(with: latest) as! Object
                    precondition(NSDictionary(dictionary: last).isEqual(to: single))
                }
            }
        }
        print("PASS process timing, memory, migration, restart, retention, isolation, corrupt cache, atomic failure and concurrent export")
    }

    static func main() async throws {
        let root = URL(fileURLWithPath: ".work/perftest", isDirectory: true)
        try byteCap(root)
        try historyChecks(root)
        let id = "synthetic-title"
        let report = GamePerformance.shared
        let config = GamePerformance.components(try Data(contentsOf: URL(fileURLWithPath: "app/artifacts.tsv")))
        precondition(config.count == 7)
        func read(_ game: String) throws -> Object {
            try GamePerformance(directory: root.appendingPathComponent("cache")).attach(id: game, to: root)
            let data = try Data(contentsOf: root.appendingPathComponent("performance.json"))
            precondition(!String(decoding: data, as: UTF8.self).contains(id))
            return try JSONSerialization.jsonObject(with: data) as! Object
        }

        var sample = FrameSample()
        precondition(sample.metrics()["onePercentLowFPS"] as? Double == nil)
        for _ in 0..<95 { sample.add(0.010) }
        for _ in 0..<4 { sample.add(0.050) }
        sample.add(0.100)
        let m = sample.metrics()
        near(m["meanFPS"], 80)
        near(m["medianMs"], 10)
        near(m["p95Ms"], 10)
        near(m["p99Ms"], 50)
        near(m["onePercentLowFPS"], 10)
        precondition(m["atLeast50Ms"] as? Int == 5 && m["atLeast100Ms"] as? Int == 1)

        report.prepare(id: id, metadata: config)
        report.present(1)
        report.begin(at: 10, thermal: "nominal")
        report.checkpoint(at: 20, thermal: "nominal")
        let empty = try read(id)
        precondition((empty["overall"] as! Object)["meanFPS"] is NSNull)
        for i in 0...600 { report.present(20 + Double(i) / 60) }
        report.checkpoint(at: 30, thermal: "fair")
        report.transition(menu: true, at: 30.1)
        report.present(31)
        report.transition(active: false, at: 32)
        report.transition(menu: false, at: 33)
        report.present(34)
        report.transition(active: true, at: 40)
        report.present(35)
        report.present(40)
        report.present(40)
        report.present(0)
        report.present(.nan)
        report.present(46)
        report.present(46 + 1.0/60)
        report.transition(menu: true, at: 46.5)
        report.checkpoint(at: 47, thermal: "fair", finished: true)
        report.present(48)
        let result = try read(id)
        let all = result["overall"] as! Object
        let segment = result["lastActiveSegment"] as! Object
        near(segment["meanFPS"], 2 / (6 + 1.0/60))
        near(segment["measuredSeconds"], 6 + 1.0/60)
        near(segment["maxMs"], 6000)
        near(segment["longFreezeSeconds"], 6)
        precondition(segment["atLeast100Ms"] as? Int == 1)
        near(result["lastSegmentStartSecond"], 30)
        near(all["meanFPS"], 602 / (6 + 601.0/60))
        near(all["p99Ms"], 16.7)
        near(result["medianRecentWindowFPS"], 60)
        near(all["measuredSeconds"], 6 + 601.0/60)
        precondition(all["intervals"] as? Int == 602 && result["presentedFrames"] as? Int == 604)
        precondition(result["activeFreezesAtLeast5s"] as? Int == 1 && result["outOfOrderOrStale"] as? Int == 2)
        precondition(result["notPresentedCallbacks"] as? Int == 2)
        let other = try read("different")
        precondition(other["unavailable"] != nil && other["configuration"] == nil)

        let log = root.appendingPathComponent("playport.log")
        try Data("fixture".utf8).write(to: log)
        guard let zip = await ProblemReport.archive([log], name: id) else { print("ZIP missing"); exit(1) }
        print("ZIP", zip.path)

        // Repeatable benchmark: warm up, pause, then play for one minute.
        let bench = GamePerformance(directory: root.appendingPathComponent("cache"))
        bench.prepare(id: "bench", metadata: ["backend": "dxmt"])
        bench.begin(at: 1, thermal: "nominal", videoMB: 3072)
        bench.present(2)
        bench.present(2.5)
        bench.transition(menu: true, at: 3)
        bench.transition(menu: false, at: 4)
        var hud = PresentRate()
        for i in 0...3600 {
            let time = 4 + Double(i) / 60
            hud.presented(at: time)
            bench.present(time)
        }
        bench.transition(menu: true, at: 64.01)
        bench.checkpoint(at: 66, thermal: "fair", finished: true)
        let measured = try read("bench")
        let play = measured["lastActiveSegment"] as! Object
        near(play["measuredSeconds"], 60)
        near(play["meanFPS"], Double(hud.reading(now: 64).fps))
        near(play["medianMs"], (hud.reading(now: 64).frameMS! * 10).rounded() / 10)
        precondition(play["atLeast100Ms"] as? Int == 0)

        precondition(measured["lastSegmentIncomplete"] as? Bool == false)
        let stale = bench.drawableGeneration
        bench.prepare(id: "bench", metadata: [:]) // refusal before the pool was acquired
        let refused = try read("bench")
        precondition(refused["overall"] == nil && refused["finished"] as? Bool == false)
        bench.prepare(id: "bench", metadata: [:])
        bench.begin(at: 100, thermal: "fair")
        bench.present(100.1, token: stale)
        bench.present(101, token: bench.drawableGeneration)
        bench.present(106, token: bench.drawableGeneration)
        bench.transition(menu: true, at: 112)
        bench.checkpoint(at: 113, thermal: "fair") // synchronize with the menu writer
        let partial = try read("bench")
        precondition(partial["finished"] as? Bool == false && partial["presentedFrames"] as? Int == 2)
        precondition(partial["lastSegmentIncomplete"] as? Bool == true)
        near(partial["lastSegmentUnpairedTailMs"], 6000)
        near((partial["overall"] as! Object)["longFreezeSeconds"], 5)
        bench.checkpoint(at: 120, thermal: "fair", finished: true)
        let ended = try read("bench")
        near(ended["lastSegmentUnpairedTailMs"], 6000)
        bench.prepare(id: "bench", metadata: [:])
        bench.begin(at: 121, thermal: "fair")
        bench.present(122)
        bench.checkpoint(at: 132, thermal: "fair", finished: true)
        let stalled = try read("bench")
        precondition(stalled["tailAtLeast5s"] as? Bool == true)
        near(stalled["lastSegmentUnpairedTailMs"], 10000)
        var huge = FrameSample()
        for i in 5...10005 { huge.add(Double(i)) }
        near(huge.metrics()["maxMs"], 10005000)
        precondition(huge.metrics()["medianMs"] as? Double == nil)

        let stress = GamePerformance(directory: root.appendingPathComponent("cache"))
        stress.prepare(id: "stress", metadata: [:])
        stress.begin(at: 1, thermal: "nominal")
        DispatchQueue.concurrentPerform(iterations: 4) { worker in
            if worker == 0 {
                for j in 1...181 { stress.checkpoint(at: 1 + Double(j * 10), thermal: "fair") }
            } else {
                for i in 1...5000 { stress.present(1 + Double(i) / 60) }
            }
        }
        for j in 0..<160 { stress.transition(menu: j % 2 == 0, at: 1812 + Double(j)) }
        stress.checkpoint(at: 2000, thermal: "fair", finished: true)
        let last = try read("stress")
        precondition((last["windows"] as! [Object]).count == 180)
        precondition((last["eventsElapsedMs"] as! [String]).count == 128)
        precondition(last["olderWindows"] as? Int == 3)
        print("PASS formulas, lifecycle, persistence, isolation, limits and concurrent callbacks")
    }
}
