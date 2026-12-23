import Foundation
import AppleWatchCursorCore

/// Compares double-tap recognition before and after learning pairs. The single taps are the
/// wearer's own recording. The pairs are SIMULATED by adding two recorded taps together at a
/// chosen distance, so they show what the rule can separate and not how a real pair feels.
enum PairReplay {
    struct Recording: Decodable { let samples: [MotionSample] }
    struct Count { var double = 0, click = 0, both = 0, none = 0, all = 0 }

    static func run(recording path: String,calibration: String) throws {
        let samples = try JSONDecoder().decode(Recording.self,from: Data(contentsOf: URL(fileURLWithPath: path))).samples
        let old = try JSONDecoder().decode(TapCalibration.self,from: Data(contentsOf: URL(fileURLWithPath: calibration)))
        var detector = TapDetector(), began = 0.0, taps: [Double] = []
        detector.threshold = old.threshold; detector.refractoryPeriod = 0.12
        for s in samples {
            if case .began? = detector.process(s) { began = s.time }
            if s.time == samples.last?.time { break }
            if detector.isCandidateActive, taps.last != began, detector.pulse >= old.profile.reference.peak*0.45 { taps.append(began) }
        }
        // A tap with another right behind it is not a lone single, so it can't build a pair.
        let singles = taps.filter { t in t-samples[0].time > 1 && samples.last!.time-t > 0.5 && !taps.contains { $0 > t && $0-t < 0.9 } }
        func seconds(_ ts: [Double]) -> String { ts.map { String(format: "%.2f",$0-samples[0].time) }.joined(separator: " ") }
        print("recorded taps:",seconds(taps),"| used to build pairs:",seconds(singles))

        func cut(_ tap: Double,_ from: Double,_ to: Double) -> [MotionSample] { samples.filter { $0.time >= tap+from && $0.time < tap+to } }
        func level(_ tap: Double) -> Vector3 { let r = cut(tap,-0.25,-0.05); return r.reduce(Vector3(0,0,0)) { $0+$1.acceleration }*(1/Double(max(1,r.count))) }
        /// One or two recorded taps on a still hand, starting 1 s in.
        func scene(_ first: Double,_ second: Double?,gap: Double = 0,gain: Double = 1,from clock: Double = 0) -> [MotionSample] {
            let a = cut(first,-0.06,0.9), b = second.map { cut($0,-0.06,0.9) } ?? [], base = level(first), other = second.map(level) ?? base
            return (0..<Int((3.2+gap)*100)).map { k in
                let t = Double(k)/100; var acceleration = base, rotation = Vector3(0.05,0,0)
                acceleration.x += 0.004*sin(t*173)
                let i = Int(((t-0.94)*100).rounded()), j = Int(((t-0.94-gap)*100).rounded())
                if a.indices.contains(i) { acceleration = acceleration+(a[i].acceleration-base)*gain; rotation = a[i].rotation }
                if b.indices.contains(j) { acceleration = acceleration+(b[j].acceleration-other)*gain; if b[j].rotation.magnitude > rotation.magnitude { rotation = b[j].rotation } }
                return .init(time: clock+t,acceleration: acceleration,rotation: rotation,yaw: 0,pitch: 0)
            }
        }
        func classify(_ scene: [MotionSample],_ calibration: TapCalibration,into count: inout Count) {
            var interpreter = TapInterpreter(calibration: calibration), doubles = 0, clicks = 0
            for s in scene { for e in interpreter.process(s) { if e == .action(.toggleControl) { doubles += 1 } else if e == .action(.singleClick) { clicks += 1 } } }
            count.all += 1
            if doubles > 0, clicks > 0 { count.both += 1 } else if doubles > 0 { count.double += 1 } else if clicks > 0 { count.click += 1 } else { count.none += 1 }
        }
        /// Runs the real guided setup: the recording, then more of its single taps, then pairs.
        func teach(gap: Double,verbose: Bool = false) -> (TapCalibration?,Set<Int>,Int) {
            var session = GuidedTapSession(), clock = samples.last!.time, used = Set<Int>(), tries = 0
            func feed(_ xs: [MotionSample]) { for s in xs { if let p = session.process(s), verbose { print(String(format: "  %6.2f",s.time-samples[0].time),p.outcome,p.count) } } }
            feed(samples)
            var i = 0
            while !session.isLearningDoubles, i < 40 { clock += 0.01; let s = scene(singles[i%singles.count],nil,from: clock); clock = s.last!.time; feed(s); i += 1 }
            while session.calibration == nil, session.isLearningDoubles, tries < 24 {
                let a = (tries*3)%singles.count, b = (tries*5+1)%singles.count; used.insert(a*100+b); tries += 1
                clock += 0.01; let s = scene(singles[a],singles[b],gap: gap,from: clock); clock = s.last!.time; feed(s)
            }
            return (session.calibration,used,tries)
        }
        func table(_ name: String,gain: Double = 1,_ pick: (Double) -> (TapCalibration?,Set<Int>)) {
            print(name)
            for step in 2...10 {
                let gap = Double(step)/10, (calibration,used) = pick(gap); var c = Count()
                guard let calibration else { print(String(format: "  gap %.1f  not learned",gap)); continue }
                for a in singles.indices { for b in singles.indices where !used.contains(a*100+b) { classify(scene(singles[a],singles[b],gap: gap,gain: gain),calibration,into: &c) } }
                print(String(format: "  gap %.1f  double %3d%%  click %3d%%  nothing %3d%%  both %d  (n=%d)",gap,c.double*100/c.all,c.click*100/c.all,c.none*100/c.all,c.both,c.all))
            }
        }
        /// The untouched recording, start to end.
        func realSingles(_ name: String,_ calibration: TapCalibration) {
            var interpreter = TapInterpreter(calibration: calibration), line: [String] = []
            for s in samples { for e in interpreter.process(s) {
                switch e {
                case .action(let a): line.append(String(format: "%.2f %@",s.time-samples[0].time,a == .toggleControl ? "DOUBLE" : "click"))
                case .note(let n,let d) where n == "tap.ambiguous": line.append(String(format: "%.2f nothing (%@)",s.time-samples[0].time,d))
                default: break
                }
            } }
            print(name,"real recording:",line.joined(separator: ", "))
        }
        print("\nguided setup replay, pairs 0.3 s apart"); let sample = teach(gap: 0.3,verbose: true)
        if let c = sample.0 { print("learned threshold \(c.threshold) peak \(c.profile.reference.peak)",c.double as Any) }
        realSingles("before:",old)
        for step in 2...10 { let g = Double(step)/10, r = teach(gap: g); if let c = r.0 { realSingles(String(format: "after, taught at %.1f (%d tries):",g,r.2),c) } else { print("after, taught at \(g): not learned in \(r.2) tries") } }
        table("\nBEFORE (simulated pairs)") { _ in (old,[]) }
        table("AFTER, taught at the same speed (simulated pairs)") { let r = teach(gap: $0); return (r.0,r.1) }
        table("AFTER, taught at the same speed, 30% softer taps (simulated pairs)",gain: 0.7) { let r = teach(gap: $0); return (r.0,r.1) }
        table("AFTER, taught at 0.3 s, used at other speeds (simulated pairs)") { _ in (sample.0,[]) }
    }
}
