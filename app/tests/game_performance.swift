// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

@main struct GamePerformanceChecks {
    typealias Object = [String: Any]
    static func near(_ a: Any?, _ b: Double) {
        precondition(abs((a as! Double) - b) < 0.0001)
    }

    static func main() async throws {
        let root = URL(fileURLWithPath: ".work/perftest", isDirectory: true)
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
