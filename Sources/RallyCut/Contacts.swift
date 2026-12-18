import Foundation

/// One ball contact inside a rally.
struct Touch: Codable, Hashable {
    var t: Double          // video time (s)
    var action: String     // serve, pass, set, attack, block, dig, free, floor
    /// true = near court (closer to the camera), false = far court, nil = unknown.
    var near: Bool?
}

/// Typical ball size (log of radius) on the far and near courts for one video.
struct SideCalibration: Codable {
    var far: Double
    var near: Double
    var sigma: Double
}

/// Finds ball contacts as sudden changes in the ball's velocity, then names them from
/// ball physics and the structure of a rally. The names are estimates, not referee-grade.
///
/// Everything here counts in frames of a 30 per second video: the speeds are per frame and the
/// windows are so many frames wide. Video at another rate is brought to that rate first
/// (`Signals.atStandardRate`), so 60 frames per second is read the same way as 30.
enum Contacts {
    /// How many rallies before and after one are used to calibrate ball size for it.
    static let neighbors = 10

    struct Contact {
        var t: Double
        var vin: (x: Double, y: Double)    // velocity before, frame widths per frame
        var vout: (x: Double, y: Double)   // velocity after
        var dv: Double
        var logRadius: Double? = nil       // ball size around the contact (log of fraction of frame width)
        var preRadius: Double? = nil       // serve only: ball size while the server holds and tosses it
        var y: Double = 0                  // height in the picture at the contact (0 = top)
        var x: Double? = nil               // sideways place in the picture at the contact (0 = left)
        var landed = false                 // the ball hit the floor here: the rally is over
    }

    /// Detections inside [t0, t1], with isolated outliers removed. `x` and `y` are in frame widths with
    /// the camera's own motion taken out (when it was measured), so a pan does not look like the ball
    /// changing speed; `yRaw` is the height in the picture as a fraction of frame height.
    private static func track(_ s: Signals, _ t0: Double, _ t1: Double)
        -> (t: [Double], x: [Double], y: [Double], yRaw: [Double], ok: [Bool]) {
        let lo = lowerBound(s.times, t0), hi = lowerBound(s.times, t1)
        guard hi > lo else { return ([], [], [], [], []) }
        let t = s.times[lo..<hi].map(Double.init)
        var x = s.x[lo..<hi].map(Double.init)
        let yRaw = s.y[lo..<hi].map(Double.init)
        let aspect = s.heightOverWidth
        var y = yRaw.map { $0 * aspect }
        if s.hasCamera && useCamera {
            // A single wild shift estimate would look like a touch; a pan is smooth, so take the
            // middle value of each three.
            func mid(_ a: [Float], _ i: Int) -> Double {
                let u = Double(a[max(lo, i - 1)]), v = Double(a[i]), w = Double(a[min(hi - 1, i + 1)])
                return max(min(u, v), min(max(u, v), w))
            }
            var px = 0.0, py = 0.0
            for i in (lo + 1)..<max(lo + 1, hi) {
                px += mid(s.cx, i); py += mid(s.cy, i)
                x[i - lo] -= px; y[i - lo] -= py * aspect
            }
        }
        var ok = s.conf[lo..<hi].map { $0 > 0.5 }
        let idx = ok.indices.filter { ok[$0] }
        if idx.count >= 3 {
            for k in 1..<(idx.count - 1) {
                let a = idx[k - 1], b = idx[k], d = idx[k + 1]
                if d - a <= 6 {
                    let f = Double(b - a) / Double(d - a)
                    let ex = x[a] + f * (x[d] - x[a]), ey = y[a] + f * (y[d] - y[a])
                    if hypot(x[b] - ex, y[b] - ey) > 0.03 { ok[b] = false }
                }
            }
        }
        return (t, x, y, yRaw, ok)
    }

    static func lowerBound(_ a: [Float], _ v: Double) -> Int {
        var lo = 0, hi = a.count
        while lo < hi { let m = (lo + hi) / 2; if Double(a[m]) < v { lo = m + 1 } else { hi = m } }
        return lo
    }

    // Research switches (environment), so each change can be measured on its own.
    static let useCamera = ProcessInfo.processInfo.environment["RALLYCUT_NO_CAMERA"] == nil
    static let useGravity = ProcessInfo.processInfo.environment["RALLYCUT_NO_GRAVITY"] == nil
    static let useRate = ProcessInfo.processInfo.environment["RALLYCUT_NO_RATE"] == nil
    static let threshold = 0.006

    static func contacts(_ s: Signals, from t0: Double, to t1: Double) -> [Contact] {
        let W = 5, separation = 6   // frames
        let aspect = s.heightOverWidth
        let (t, x, y, yRaw, ok) = track(s, t0, t1)
        let n = t.count
        guard n > 2 * W else { return [] }

        // Gravity bends every flight downward, which a straight-line fit reads as a small steady
        // change of velocity. How strong it looks depends on how far away the ball is, so it is
        // measured from the flight itself: the typical downward bend over the frames on one side.
        var bend = [Double?](repeating: nil, count: n)
        if useGravity && n > 6 {
            for i in 3..<(n - 3) where ok[i - 3] && ok[i] && ok[i + 3] { bend[i] = (y[i + 3] - 2 * y[i] + y[i - 3]) / 9 }
        }
        func median(_ v: [Double]) -> Double { let s = v.sorted(); return s[s.count / 2] }
        let allBend = bend.compactMap { $0 }
        let typical = allBend.count >= 8 ? median(allBend) : 0
        func gravity(_ lo: Int, _ hi: Int) -> Double {
            guard useGravity else { return 0 }
            let from = min(n, max(0, lo)), to = max(from, min(n, hi))
            let v = bend[from..<to].compactMap { $0 }
            return max(0, min(0.003, v.count >= 4 ? median(v) : typical))
        }

        /// Fit of position against frame index, centered on `i`: a straight line sideways, and a
        /// line plus the given gravity bend vertically. The velocities are those at `i`.
        func fit(_ lo: Int, _ hi: Int, _ i: Int, _ g: Double = 0) -> (vx: Double, vy: Double, x0: Double, y0: Double)? {
            var ks = [Int]()
            for k in lo..<hi where ok[k] { ks.append(k) }
            guard ks.count >= 3, ks.last! - ks.first! >= 2 else { return nil }
            let m = Double(ks.count)
            var su = 0.0, suu = 0.0, sx = 0.0, sux = 0.0, sy = 0.0, suy = 0.0
            for k in ks {
                let u = Double(k - i), yk = y[k] - 0.5 * g * u * u
                su += u; suu += u * u; sx += x[k]; sux += u * x[k]; sy += yk; suy += u * yk
            }
            let den = m * suu - su * su
            guard abs(den) > 1e-12 else { return nil }
            let vx = (m * sux - su * sx) / den, vy = (m * suy - su * sy) / den
            return (vx, vy, (sx - vx * su) / m, (sy - vy * su) / m)
        }

        var score = [Double](repeating: 0, count: n)
        var vin = [(x: Double, y: Double)](repeating: (0, 0), count: n)
        var vout = vin
        var height = [Double](repeating: 0, count: n)
        for i in 0..<n {
            guard let a = fit(max(0, i - W), i + 1, i, gravity(i - 14, i - 2)),
                  let b = fit(i, min(n, i + W + 1), i, gravity(i + 3, i + 15)) else { continue }
            // Both fits must put the ball in about the same place: same object before and after.
            if hypot(a.x0 - b.x0, a.y0 - b.y0) > 0.03 { continue }
            vin[i] = (a.vx, a.vy); vout[i] = (b.vx, b.vy); height[i] = (a.y0 + b.y0) / 2
            score[i] = hypot(b.vx - a.vx, b.vy - a.vy)
        }
        // A hard hit often blurs the ball for a few frames. If the flight before a short gap and
        // the flight after it disagree, the contact happened inside the gap.
        let idx = ok.indices.filter { ok[$0] }
        if idx.count >= 2 {
            for j in 0..<(idx.count - 1) {
                let a_ = idx[j], b_ = idx[j + 1]
                guard b_ - a_ >= 3, b_ - a_ <= 20 else { continue }
                let m = (a_ + b_) / 2
                guard let a = fit(max(0, a_ - W), a_ + 1, m, gravity(a_ - 14, a_ - 2)),
                      let b = fit(b_, min(n, b_ + W + 1), m, gravity(b_ + 3, b_ + 15)) else { continue }
                if hypot(a.x0 - b.x0, a.y0 - b.y0) > 0.03 + 0.01 * Double(b_ - a_) { continue }
                // Same sideways speed with only the vertical speed turning downward is gravity
                // (the ball arcing out of the top of the frame and back), not a touch.
                if abs(b.vx - a.vx) < 0.004 && b.vy > a.vy { continue }
                vin[m] = (a.vx, a.vy); vout[m] = (b.vx, b.vy); height[m] = (a.y0 + b.y0) / 2
                score[m] = hypot(b.vx - a.vx, b.vy - a.vy)
            }
        }

        // Strongest first, keeping contacts at least `separation` frames apart.
        var taken = [Bool](repeating: false, count: n)
        var out = [Contact]()
        for i in score.indices.sorted(by: { score[$0] > score[$1] || (score[$0] == score[$1] && $0 < $1) }) {
            if score[i] < threshold { break }
            let lo = max(0, i - separation), hi = min(n, i + separation + 1)
            if taken[lo..<hi].contains(true) { continue }
            // The ball only slowing down along the same line is the camera starting to pan after it,
            // not a touch: a touch turns the ball.
            let si = hypot(vin[i].x, vin[i].y), so = hypot(vout[i].x, vout[i].y)
            if si > 0.008, so > 0.45 * si, so < si, score[i] < 0.015,
               (vin[i].x * vout[i].x + vin[i].y * vout[i].y) / (si * so) > 0.97 { continue }
            taken[i] = true
            var c = Contact(t: t[i], vin: vin[i], vout: vout[i], dv: score[i])
            // Height in the picture: from the detections around the contact, not the camera-corrected track.
            let around = (max(0, i - 2)...min(n - 1, i + 2)).filter { ok[$0] }.map { yRaw[$0] }
            c.y = around.isEmpty ? height[i] / aspect : around.reduce(0, +) / Double(around.count)
            let first = lowerBound(s.times, t0)
            let xs = (max(0, i - 2)...min(n - 1, i + 2)).filter { ok[$0] }.map { Double(s.x[first + $0]) }
            if !xs.isEmpty { c.x = xs.reduce(0, +) / Double(xs.count) }
            out.append(c)
        }
        return out.sorted { $0.t < $1.t }
    }

    /// First and last moment of sustained airborne flight in [t0, t1].
    static func airSpan(_ s: Signals, from t0: Double, to t1: Double, p: Segmenter.Params = .init()) -> (Double, Double)? {
        let lo = lowerBound(s.times, t0), hi = lowerBound(s.times, t1)
        let n = hi - lo
        guard n > 16 else { return nil }
        let aspect = s.heightOverWidth
        var flight = [Bool](repeating: false, count: n)
        for k in 1...3 {
            for i in k..<n where s.conf[lo + i] > p.conf && s.conf[lo + i - k] > p.conf {
                let dx = Double(s.x[lo + i] - s.x[lo + i - k]), dy = Double(s.y[lo + i] - s.y[lo + i - k]) * aspect
                let d = hypot(dx, dy) / Double(k)
                if d > Double(p.dMin) && d < Double(p.dMax) { flight[i] = true; flight[i - k] = true }
            }
        }
        var prefix = [Int](repeating: 0, count: n + 1)
        for i in 0..<n { prefix[i + 1] = prefix[i] + (flight[i] && s.y[lo + i] < p.highY ? 1 : 0) }
        var first: Int?, last: Int?
        for i in 0..<(n - 15) where prefix[i + 15] - prefix[i] >= 8 { if first == nil { first = i }; last = i }
        guard let first, let last else { return nil }
        return (Double(s.times[lo + first]), Double(s.times[lo + last + 14]))
    }

    // MARK: - Live contacts, sides, names

    /// The contacts of the live rally in [start, end], serve first, plus the end of sustained flight.
    static func live(_ s: Signals, start: Double, end: Double) -> (contacts: [Contact], airStart: Double, airEnd: Double)? {
        guard let (a0, flightEnd) = airSpan(s, from: start, to: end) else { return nil }
        // The referee whistles when the ball is dead: whatever the ball does after that (bouncing,
        // being rolled back) is not play.
        var a1 = flightEnd
        if let w = s.whistles.last(where: { $0.t > a0 + 1.0 && $0.t < flightEnd && $0.t > flightEnd - 3.0 }) { a1 = w.t - 0.25 }
        let c = contacts(s, from: start, to: end)
        // Serve: the first contact around the start of sustained flight that is followed by a real
        // flight (>= 0.7 s to the next contact). Bounces and the toss are followed by another touch at once.
        // The toss of a jump serve also flies for a while: the ball goes nearly straight up and the
        // next contact (the hit) comes soon after, well above the place it was let go.
        func toss(_ k: Int) -> Bool {
            guard k + 1 < c.count else { return false }
            let v = c[k].vout
            return v.y < 0 && abs(v.x) < 0.5 * -v.y && c[k + 1].t - c[k].t < 1.3 && c[k].y - c[k + 1].y > 0.15
        }
        func flies(_ k: Int) -> Bool { (k + 1 >= c.count || c[k + 1].t - c[k].t >= 0.7) && !toss(k) }
        let near = c.indices.first { c[$0].t >= a0 - 0.6 && c[$0].t <= a0 + 1.0 && flies($0) }
        let wide = c.indices.first { c[$0].t >= a0 - 2.0 && c[$0].t <= a0 + 1.5 && flies($0) }
        // If the serve hit itself was not caught (far server, ball picked up only once in flight),
        // the start of flight stands in for it.
        var live: [Contact]
        if let first = near ?? wide {
            live = c[first...].filter { $0.t <= a1 + 0.4 }
        } else {
            live = [Contact(t: a0, vin: (0, 0), vout: (0, 0), dv: 0)] + c.filter { $0.t > a0 + 0.3 && $0.t <= a1 + 0.4 }
        }
        guard !live.isEmpty else { return nil }
        // "Flight" ends when the ball drops below hand height, which is before it lands. If the last
        // contact was up high (or the ball kept falling after it), it was not the landing itself: the
        // next contact soon after, low in the picture with the ball coming down, is.
        if a1 == flightEnd, let last = live.last, last.y < 0.50 || last.vout.y > 0.003,
           let k = c.firstIndex(where: { $0.t > max(last.t, a1 + 0.4) }),
           c[k].t - last.t <= 1.2, c[k].y > 0.52, c[k].vin.y > 0 {
            var f = c[k]; f.landed = true
            live.append(f)
        }
        // A ball bouncing on the floor looks like touches in quick succession, low in the picture.
        // Players cannot touch the ball that fast (only a block is that quick, and it is up high),
        // so the first of them is the landing and the rally ends there.
        let low = 0.52
        if live.count > 2 {
            for k in 1..<(live.count - 1) where live[k + 1].t - live[k].t < 0.5 && live[k].y > low && live[k + 1].y > low && live[k].vin.y > 0 {
                live[k].landed = true
                live.removeSubrange((k + 1)...)
                break
            }
        }
        // A last contact low in the picture with the ball coming down, right as flight ends, is the landing too.
        if live.count > 1, let last = live.last, !last.landed, last.y > 0.58, last.vin.y > 0, a1 - last.t < 1.0 {
            live[live.count - 1].landed = true
        }
        if s.hasBallSize {
            for k in live.indices {
                let before = k == 0 ? nil : logRadius(s, from: live[k].t - 0.3, to: live[k].t - 0.02)
                let after = logRadius(s, from: live[k].t + 0.02, to: live[k].t + (k == 0 ? 0.25 : 0.3))
                let vals = [before, after].compactMap { $0 }
                live[k].logRadius = vals.isEmpty ? logRadius(s, from: live[k].t - 0.3, to: live[k].t + 0.3) : vals.reduce(0, +) / Double(vals.count)
            }
            // A ball in the server's hands is slow and sharp, so its size is far more reliable than in flight.
            live[0].preRadius = logRadius(s, from: live[0].t - 2.5, to: live[0].t - 0.05, atLeast: 3)

        }
        return (live, a0, a1)
    }

    /// Median log radius of confident detections in a time window.
    private static func logRadius(_ s: Signals, from t0: Double, to t1: Double, atLeast: Int = 2) -> Double? {
        let lo = lowerBound(s.times, t0), hi = lowerBound(s.times, t1)
        var v = [Double]()
        for i in lo..<max(lo, hi) where s.conf[i] > 0.5 && s.r[i] > 1e-4 { v.append(log(Double(s.r[i]))) }
        guard v.count >= atLeast else { return nil }
        v.sort()
        return v.count % 2 == 1 ? v[v.count / 2] : (v[v.count / 2 - 1] + v[v.count / 2]) / 2
    }

    /// Splits all ball-size readings of a video into a far and a near cluster (1-D two-means).
    static func calibrate(_ readings: [Double], atLeast: Int = 40, apart: Double = 1.2) -> SideCalibration? {
        guard readings.count >= atLeast else { return nil }
        let v = readings.sorted()
        var lo = v[v.count / 5], hi = v[v.count * 4 / 5]
        var split = 0
        for _ in 0..<30 {
            let mid = (lo + hi) / 2
            split = v.firstIndex { $0 > mid } ?? v.count
            guard split > 0, split < v.count else { return nil }
            lo = v[..<split].reduce(0, +) / Double(split)
            hi = v[split...].reduce(0, +) / Double(v.count - split)
        }
        var ss = 0.0
        for (i, x) in v.enumerated() { let d = x - (i < split ? lo : hi); ss += d * d }
        let sigma = max(0.05, (ss / Double(v.count)).squareRoot())
        // Two clusters must be clearly apart, otherwise ball size says nothing about sides in this video.
        guard hi - lo > apart * sigma else { return nil }
        return SideCalibration(far: lo, near: hi, sigma: sigma)
    }

    static let placeWeight = ProcessInfo.processInfo.environment["RALLYCUT_PLACE"].flatMap(Double.init) ?? 0.5

    /// Where in the picture each court's touches happen (sideways), learned from the video itself.
    struct Places { var far: (mean: Double, sd: Double), near: (mean: Double, sd: Double) }

    /// True when the camera stands still (a tripod), so a place in the picture means a place in the gym.
    static func cameraIsStill(_ s: Signals) -> Bool {
        guard s.hasCamera, s.cx.count > 100 else { return false }
        let step = max(1, s.cx.count / 5000)
        let v = stride(from: 0, to: s.cx.count, by: step).map { abs(s.cx[$0]) }.sorted()
        return v[v.count * 95 / 100] < 0.001
    }

    /// Touches for a whole list of rallies. Ball size depends on zoom, and a camera can get
    /// zoomed during a match, so each rally is calibrated against its neighbors in time only.
    static func allTouches(_ s: Signals, spans: [(start: Double, end: Double, calibrate: Bool)], window: Int = neighbors) -> [[Touch]] {
        let s = useRate ? s.atStandardRate() : s
        let lives = spans.map { live(s, start: $0.start, end: $0.end) }
        // First pass: courts from ball size and the rules of the game.
        var contacts = [[Contact]](repeating: [], count: spans.count)
        var cals = [SideCalibration?](repeating: nil, count: spans.count)
        var serves = [Bool?](repeating: nil, count: spans.count)
        var side = [[Bool]?](repeating: nil, count: spans.count)
        var kinds = [[Int]?](repeating: nil, count: spans.count)
        for i in spans.indices {
            guard let mine = lives[i] else { continue }
            var cal: SideCalibration?
            var serveNear: Bool?
            if s.hasBallSize {
                var readings = [Double](), pre = [Double]()
                for j in max(0, i - window)...min(spans.count - 1, i + window) where spans[j].calibrate || j == i {
                    readings += (lives[j]?.contacts ?? []).compactMap(\.logRadius)
                    if let p = lives[j]?.contacts.first?.preRadius { pre.append(p) }
                }
                cal = calibrate(readings)
                if let p = mine.contacts[0].preRadius, let sc = calibrate(pre, atLeast: 8, apart: 2.5) {
                    serveNear = p > (sc.far + sc.near) / 2
                }
            }
            cals[i] = cal; serves[i] = serveNear; contacts[i] = mine.contacts
            if let cal { let r = decode(mine.contacts, cal, serveNear: serveNear, airStart: mine.airStart); (contacts[i], side[i], kinds[i]) = (r.contacts, r.side, r.kind) }
        }
        // Second pass, for a camera that stands still: each court's touches happen in their own part
        // of the picture. Learn where from the first pass, then decide again with both cues.
        if placeWeight > 0 && cameraIsStill(s) {
            for _ in 0..<2 {
                var next = side, nextContacts = contacts, nextKinds = kinds
                for i in spans.indices {
                    guard let cal = cals[i] else { continue }
                    var far = [Double](), near = [Double]()
                    for j in max(0, i - window)...min(spans.count - 1, i + window) where spans[j].calibrate || j == i {
                        guard let sj = side[j] else { continue }
                        for (k, c) in contacts[j].enumerated() {
                            if let x = c.x { if sj[k] { near.append(x) } else { far.append(x) } }
                        }
                    }
                    guard far.count >= 15, near.count >= 15 else { continue }
                    func stats(_ v: [Double]) -> (mean: Double, sd: Double) {
                        let m = v.reduce(0, +) / Double(v.count)
                        return (m, max(0.03, (v.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(v.count)).squareRoot()))
                    }
                    let places = Places(far: stats(far), near: stats(near))
                    let r = decode(lives[i]!.contacts, cal, serveNear: serves[i], airStart: lives[i]!.airStart, places: places)
                    (nextContacts[i], next[i], nextKinds[i]) = (r.contacts, r.side, r.kind)
                }
                side = next; contacts = nextContacts; kinds = nextKinds
            }
        }
        return spans.indices.map { i in
            guard let mine = lives[i] else { return [] }
            return name(contacts[i], airEnd: mine.airEnd, side: side[i], serveNear: serves[i], kind: kinds[i])
        }
    }

    /// Most likely court (true = near) for each contact. Ball size gives a noisy reading per touch;
    /// the rules of the game do the rest: a serve always crosses, and a side has at most three touches.
    static func sides(_ live: [Contact], _ cal: SideCalibration, serveNear: Bool? = nil, places: Places? = nil) -> [Bool] {
        sidesScored(live, cal, serveNear: serveNear, places: places).side
    }

    static let startChoice = ProcessInfo.processInfo.environment["RALLYCUT_NO_START"] == nil

    /// Decides where the rally really starts, together with the courts. The first contact found is
    /// usually the serve, but not always:
    /// - the serve hit itself may not have been seen (far server, ball picked up only in flight), so the
    ///   first contact is the reception: likely when the ball had already been flying for a while;
    /// - or the first contact is ball handling before the serve (a bounce, a catch), and the serve is the next one.
    /// Each reading is scored by how well the courts then fit ball size, place and the rules.
    static func decode(_ c: [Contact], _ cal: SideCalibration, serveNear: Bool?, airStart: Double, places: Places? = nil)
        -> (contacts: [Contact], side: [Bool], kind: [Int]) {
        // One court cannot play the ball twice within a quarter second (only a block is that quick,
        // and it is on the other court): such a pair is one touch seen twice. The weaker one is
        // dropped and the rally is read again.
        var list = c
        var r = decodeStart(list, cal, serveNear: serveNear, airStart: airStart, places: places)
        let gap = 0.25
        for _ in 0..<3 {
            var found: Int?
            for k in 2..<max(2, r.contacts.count) {
                let a = r.contacts[k - 1], b = r.contacts[k]
                if r.side[k] == r.side[k - 1], r.kind[k] != 3, r.kind[k - 1] != 3, !b.landed, b.t - a.t < gap { found = k; break }
            }
            guard let k = found else { break }
            let drop = r.contacts[k].dv > r.contacts[k - 1].dv ? r.contacts[k - 1].t : r.contacts[k].t
            list.removeAll { $0.t == drop }
            r = decodeStart(list, cal, serveNear: serveNear, airStart: airStart, places: places)
        }
        return r
    }

    static func decodeStart(_ c: [Contact], _ cal: SideCalibration, serveNear: Bool?, airStart: Double, places: Places? = nil)
        -> (contacts: [Contact], side: [Bool], kind: [Int]) {
        // Nobody can touch a served ball within 0.4 s of the hit: such a contact is blur, or the ball brushing the net.
        func clean(_ l: [Contact]) -> [Contact] {
            guard startChoice, let s = l.first, s.dv > 0 else { return l }
            return [s] + l.dropFirst().filter { $0.t - s.t >= 0.4 }
        }
        let c0 = clean(c)
        let plain = sidesScored(c0, cal, serveNear: serveNear, places: places)
        guard startChoice, let first = c.first, first.dv > 0 else { return (c0, plain.side, plain.kind) }
        let late = first.t - airStart > 0.8
        var best = (contacts: c0, side: plain.side, kind: plain.kind, score: plain.score + log(late ? 0.4 : 0.9))
        if first.t - airStart > 0.3 {
            var serve = Contact(t: airStart, vin: (0, 0), vout: (0, 0), dv: 0)
            serve.preRadius = first.preRadius
            let list = [serve] + c
            let r = sidesScored(list, cal, serveNear: serveNear, places: places)
            let score = r.score + log(late ? 0.6 : 0.03)
            if score > best.score { best = (list, r.side, r.kind, score) }
        }
        if c.count >= 3, first.t - airStart <= 0.3 {
            var list = Array(c.dropFirst())
            list[0].preRadius = first.preRadius
            list = clean(list)
            let r = sidesScored(list, cal, serveNear: serveNear, places: places)
            // The dropped contact still has to be paid for, as if it could be on either court.
            let junk = max(emission(first, true, cal, places), emission(first, false, cal, places))
            let odd = first.y > 0.52 || first.dv > 0.1     // low in the picture, or faster than a ball can go
            let score = r.score + junk + log(odd ? 0.3 : 0.07)
            if score > best.score { best = (list, r.side, r.kind, score) }
        }
        return (best.contacts, best.side, best.kind)
    }

    private static func emission(_ d: Contact, _ near: Bool, _ cal: SideCalibration, _ places: Places?) -> Double {
        let temper = 0.5, clip = 3.0
        var e = 0.0
        if let lr = d.logRadius {
            let z = (lr - (near ? cal.near : cal.far)) / cal.sigma
            e += max(-0.5 * z * z * temper, -clip)      // clipped so one bad reading cannot dominate
        }
        if let places, let x = d.x {
            let p = near ? places.near : places.far
            let z = (x - p.mean) / p.sd
            e += max(-0.5 * z * z * placeWeight, -clip) - placeWeight * log(p.sd)
        }
        return e
    }

    /// Courts by the rules of the game. State = court x (first, second, third touch, block). A block is
    /// a touch on the other court right after the ball was sent over; it does not count as one of the
    /// three touches, and after it the ball may come down on either court.
    static func sidesScored(_ live: [Contact], _ cal: SideCalibration, serveNear: Bool? = nil, places: Places? = nil) -> (side: [Bool], kind: [Int], score: Double) {
        let n = live.count
        guard n > 0 else { return ([], [], 0) }
        func emit(_ d: Contact, _ near: Bool) -> Double { emission(d, near, cal, places) }
        let stay = 0.92                    // chance the same side plays the ball again after its first, second touch
        let none = -1e9, S = 8
        var score = [Double](repeating: none, count: S)
        score[2] = emit(live[0], false); score[4 + 2] = emit(live[0], true)   // the serve acts as a "third touch": it must cross
        if let serveNear { score[serveNear ? 2 : 4 + 2] -= 12 }               // the serving end read before the hit nearly settles it
        var back = [[Int]]()
        for i in 1..<max(1, n) {
            let dt = live[i].t - live[i - 1].t
            let quick = dt < 0.45
            var next = [Double](repeating: none, count: S), from = [Int](repeating: 0, count: S)
            for st in 0..<S {
                let side = st / 4, k = st % 4
                for prev in 0..<S where score[prev] > none / 2 {
                    let pside = prev / 4, pk = prev % 4
                    var p = 0.0
                    if pk == 3 {                 // after a block: either court digs it up
                        if k == 0 { p = 0.5 }
                        else if k == 3 && pside == side && quick { p = 0.05 }   // two blockers' hands
                    } else if pside == side {
                        if pk < 2 && k == pk + 1 { p = quick ? 0.3 : stay }
                        else if pk == 2 && k == 0 { p = i == 1 ? 0.02 : 0.08 }   // same side again after three: an unseen block, or a miss
                    } else if pk == 2 {                 // the third touch (or the serve) crossed
                        if i == 1 { p = k == 0 ? 0.98 : 0 }
                        else if quick { p = k == 3 ? 0.8 : k == 0 ? 0.2 : 0 }
                        else { p = k == 0 ? 0.92 : 0 }
                    } else {                            // sent over on the first or second touch
                        if quick { p = k == 3 ? 0.35 : k == 0 ? 0.35 : 0 }
                        else { p = k == 0 ? 1 - stay : 0 }
                    }
                    if p <= 0 { continue }
                    let v = score[prev] + log(p)
                    if v > next[st] { next[st] = v; from[st] = prev }
                }
                if next[st] > none / 2 { next[st] += emit(live[i], side == 1) }
            }
            score = next; back.append(from)
        }
        var st = score.indices.max { score[$0] < score[$1] }!
        let total = score[st]
        var path = [st]
        for from in back.reversed() { st = from[st]; path.append(st) }
        path.reverse()
        return (path.map { $0 / 4 == 1 }, path.map { $0 % 4 }, total)
    }

    /// The live touches of one rally, named, without court sides (used for quick checks).
    static func touches(_ s: Signals, start: Double, end: Double) -> [Touch] {
        let s = useRate ? s.atStandardRate() : s
        guard let (live, _, a1) = live(s, start: start, end: end) else { return [] }
        return name(live, airEnd: a1, side: nil, serveNear: nil, kind: nil)
    }

    /// Names the contacts of a live rally, using the court of each contact when known.
    static func name(_ live: [Contact], airEnd a1: Double, side: [Bool]?, serveNear: Bool?, kind: [Int]?) -> [Touch] {
        func speed(_ v: (x: Double, y: Double)) -> Double { hypot(v.x, v.y) }
        // A free ball goes nearly straight up; an attack seen from behind the court can rise in the picture too.
        func rising(_ d: Contact) -> Bool { d.vout.y < -0.85 * speed(d.vout) && speed(d.vout) > 0.004 }
        // A free ball also hangs in the air: the other side plays it more than a second later. A ball
        // that is played sooner was hit hard, even if it rose in the picture.
        func lofted(_ k: Int) -> Bool { rising(live[k]) && (k + 1 >= live.count || live[k + 1].t - live[k].t >= 1.1) }

        guard !live.isEmpty else { return [] }
        var out = [Touch(t: live[0].t, action: "serve", near: side?[0] ?? serveNear)]
        var touch = 0, prev = "serve"
        for k in 1..<max(1, live.count) {
            let d = live[k], dt = d.t - live[k - 1].t
            var act: String
            if let side, let kind {
                // Named from the decoded state: which court, and which of its touches this is.
                let crossesOut = k + 1 < live.count && side[k + 1] != side[k]
                switch kind[k] {
                case 3: act = "block"
                case 0: act = (prev == "serve" || prev == "free") ? "pass" : "dig"
                case 1: act = crossesOut ? (lofted(k) ? "free" : "attack") : "set"
                default: act = lofted(k) ? "free" : "attack"
                }
            } else if let side {
                // Sides known: the ball crossed the net exactly when the side changes.
                let crossedIn = side[k] != side[k - 1]
                let crossesOut = k + 1 < live.count && side[k + 1] != side[k]
                if crossedIn {
                    if prev == "attack" && dt < 0.45 { act = "block"; touch = 0 }
                    else { act = (prev == "serve" || prev == "free") ? "pass" : "dig"; touch = 1 }
                } else {
                    touch += 1
                    if touch == 1 { act = "dig" }                       // first touch after our own block
                    else if crossesOut { act = rising(d) ? "free" : "attack" }
                    else { act = touch == 2 ? "set" : "attack" }
                }
            } else if ["attack", "serve", "free", "block"].contains(prev) {
                if prev == "attack" && dt < 0.45 { act = "block" }
                else { act = (prev == "serve" || prev == "free") ? "pass" : "dig"; touch = 1 }
            } else {
                touch += 1
                if touch >= 3 { act = rising(d) ? "free" : "attack" }
                else { act = rising(d) ? "set" : "attack" }
                if act == "attack" || act == "free" { touch = 0 }
            }
            if d.landed { act = "floor" }
            out.append(Touch(t: d.t, action: act, near: side?[k])); prev = act
        }
        // The rally ends when the ball lands: a last first-touch that arrives falling, with no play after it.
        // The same goes for a "touch" that is really the bounce: the ball comes down, goes back up
        // slower, and play stops.
        if out.count > 1, let lastC = live.last, lastC.vin.y > 0, a1 - lastC.t < 1.0 {
            let last = out[out.count - 1].action
            let bounce = lastC.vout.y < 0 && speed(lastC.vout) < speed(lastC.vin)
            if ["dig", "pass"].contains(last) || (bounce && ["set", "free", "attack"].contains(last)) {
                out[out.count - 1].action = "floor"
            }
        }
        return out
    }
}
