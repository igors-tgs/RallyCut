import Foundation

/// Turns ball observations and whistles into rallies.
///
/// 1. A frame counts as "airborne" when the ball is seen in it and in a neighboring frame,
///    having moved a plausible distance (not stationary, not teleporting), and it is above
///    hand height. That last part ignores the server bouncing the ball and balls rolled back.
/// 2. Stretches where many frames are airborne become candidate rallies.
/// 3. Referee whistles snap the boundaries (serve whistle before, end whistle after) and
///    weed out short tosses, which have no serve whistle of their own.
enum Segmenter {
    struct Params {
        var conf: Float = 0.5        // minimum heat-map peak to trust a detection
        var dMin: Float = 0.003      // per-frame movement bounds, in frame widths
        var dMax: Float = 0.06
        var highY: Float = 0.47      // "above hand height" line, fraction of frame height from the top
        var window = 1.0             // seconds of smoothing
        var hi = 0.5, lo = 0.2       // hysteresis on the airborne fraction
        var gap = 3.0                // join candidates closer than this with no whistle between
        var minLen = 1.0             // shortest ball activity considered at all
        var short = 2.5              // candidates shorter than this need their own serve whistle
        var serveLead = 8.0          // how far before the ball a serve whistle may be
        var serveAfter = 1.5         // how far after the ball starts a serve whistle may be
        var endLag = 4.0             // how far after the ball an end whistle may be
        var dead = 8.0               // the ball cannot be back in play sooner than this after a rally
    }

    /// `touches: false` leaves the touches out, for callers that only want where the rallies are.
    static func segment(_ s: Signals, _ p: Params = Params(), touches: Bool = true) -> [Rally] {
        // "Moved a plausible distance" is per frame: read every video at the rate these numbers are for.
        let s = Contacts.useRate ? s.atStandardRate() : s
        let n = s.times.count
        // Timestamps that do not advance (a damaged file) would make the frame rate below meaningless.
        guard n > 30, s.times[n - 1] > s.times[0] else { return [] }
        let aspect = Float(s.heightOverWidth)
        var flight = [Bool](repeating: false, count: n)
        for k in 1...3 {
            for i in k..<n where s.conf[i] > p.conf && s.conf[i - k] > p.conf {
                let dx = s.x[i] - s.x[i - k], dy = (s.y[i] - s.y[i - k]) * aspect
                let d = (dx * dx + dy * dy).squareRoot() / Float(k)
                if d > p.dMin && d < p.dMax { flight[i] = true; flight[i - k] = true }
            }
        }
        let fps = Double(n - 1) / Double(s.times[n - 1] - s.times[0])
        let w = max(3, Int(p.window * fps))
        var prefix = [Int](repeating: 0, count: n + 1)
        for i in 0..<n { prefix[i + 1] = prefix[i] + (flight[i] && s.y[i] < p.highY ? 1 : 0) }
        var act = [Double](repeating: 0, count: n)
        for i in 0..<n {
            let a = max(0, i - w / 2), b = min(n, i - w / 2 + w)
            act[i] = Double(prefix[b] - prefix[a]) / Double(w)
        }

        // Hysteresis: runs above `lo` that reach `hi`.
        func t(_ i: Int) -> Double { Double(s.times[i]) }
        var cands = [(a0: Double, a1: Double)]()
        var i = 0
        while i < n {
            if act[i] > p.lo {
                var j = i, peak = act[i]
                while j + 1 < n && act[j + 1] > p.lo { j += 1; peak = max(peak, act[j]) }
                if peak > p.hi { cands.append((t(i), t(j))) }
                i = j + 1
            } else { i += 1 }
        }

        // A double-blown whistle is one event.
        var wh = [Whistle]()
        for e in s.whistles {
            if let last = wh.last, e.t - (last.t + last.dur) < 1.5 { wh[wh.count - 1].dur = e.t + e.dur - last.t }
            else { wh.append(e) }
        }

        var merged = [(a0: Double, a1: Double)]()
        for c in cands {
            if let last = merged.last, c.a0 - last.a1 < p.gap,
               !wh.contains(where: { $0.t > last.a1 - 0.3 && $0.t < c.a0 + 0.3 }) {
                merged[merged.count - 1].a1 = c.a1
            } else { merged.append(c) }
        }

        // Dead time: when two candidates are closer than `dead`, the one with less airborne
        // time is ball handling (a toss to the server, a ball kicked away), not a rally.
        merged = merged.filter { $0.a1 - $0.a0 >= p.minLen }
        func index(_ time: Double) -> Int {
            var lo = 0, hi = n
            while lo < hi { let mid = (lo + hi) / 2; if Double(s.times[mid]) < time { lo = mid + 1 } else { hi = mid } }
            return lo
        }
        func air(_ c: (a0: Double, a1: Double)) -> Int { prefix[min(n, index(c.a1) + 1)] - prefix[index(c.a0)] }
        var k = 1
        while k < merged.count {
            if merged[k].a0 - merged[k - 1].a1 < p.dead {
                merged.remove(at: air(merged[k]) < air(merged[k - 1]) ? k : k - 1)
                k = max(1, k - 1)
            } else { k += 1 }
        }

        // Without audible whistles (practice, beach, muted video) short candidates can't be required to have one.
        let hasWhistles = Double(wh.count) >= 0.5 * Double(max(1, merged.count))
        var used = Set<Int>()
        var out = [Rally]()
        var last: (m: (a0: Double, a1: Double), pre: Int?, post: Int?)?
        for m in merged {
            // Each whistle plays one role: the one that ended the previous rally cannot start this one.
            var pre = wh.indices.last { wh[$0].t >= m.a0 - p.serveLead && wh[$0].t <= m.a0 + p.serveAfter && !used.contains($0) }
            // Unless the previous "rally" was only ball handling before this serve (less ball in the
            // air than this one, and play resuming right after its supposed end whistle): then that
            // whistle was this rally's serve whistle.
            if pre == nil, let l = last, let lp = l.post, wh[lp].t >= m.a0 - p.serveLead, wh[lp].t <= m.a0 + p.serveAfter,
               m.a0 - l.m.a1 < p.dead + 4, air(l.m) < air(m), !out.isEmpty {
                pre = lp
                let whistled = l.pre != nil
                out[out.count - 1].end = min(s.duration, l.m.a1 + 2.5)
                out[out.count - 1].whistled = whistled
                out[out.count - 1].keep = whistled || !hasWhistles
            }
            let post = wh.indices.first { wh[$0].t >= m.a1 - 1.0 && wh[$0].t <= m.a1 + p.endLag && !used.contains($0) && $0 > (pre ?? -1) }
            if m.a1 - m.a0 < p.short && hasWhistles && pre == nil { continue }   // a toss back to the server
            var start = pre.map { wh[$0].t - 0.7 } ?? m.a0 - 3.0
            let end = post.map { wh[$0].t + wh[$0].dur + 1.0 } ?? m.a1 + 2.5
            if let pre { used.insert(pre) }
            if let post { used.insert(post) }
            if let prev = out.last, start < prev.end { start = max(start, min(prev.end, m.a0 - 1.0)) }
            let whistled = pre != nil || post != nil
            // In a refereed match, play with no whistle at either end is warm-up hitting: listed, but not kept.
            out.append(Rally(start: max(0, start), end: min(s.duration, end), keep: whistled || !hasWhistles, whistled: whistled))
            last = (m, pre, post)
        }
        if touches { addTouches(to: &out, from: s) }
        return out
    }

    /// (Re)computes the touches of every rally, except those the user edited or checked by hand.
    /// Discarded rallies get touches too, but only kept ones are used to calibrate ball size, since
    /// warm-up hitting happens anywhere on the court.
    static func addTouches(to rallies: inout [Rally], from s: Signals) {
        let all = Contacts.allTouches(s, spans: rallies.map { ($0.start, $0.end, $0.keep) })
        for i in rallies.indices where !rallies[i].touchesLocked { rallies[i].touches = all[i] }
    }

    /// The same for one rally. Its touches depend on the rallies around it (ball size is calibrated
    /// against neighbors in time), so those are read too, but only this one is changed.
    static func addTouches(to rallies: inout [Rally], from s: Signals, only i: Int) {
        guard rallies.indices.contains(i), !rallies[i].touchesLocked else { return }
        let reach = 3 * Contacts.neighbors
        let lo = max(0, i - reach), hi = min(rallies.count - 1, i + reach)
        let all = Contacts.allTouches(s, spans: rallies[lo...hi].map { ($0.start, $0.end, $0.keep) })
        rallies[i].touches = all[i - lo]
    }
}
