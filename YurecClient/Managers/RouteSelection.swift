import Foundation

struct RouteSample: Equatable {
    let ms: Int
    let full: Bool
    let country: String?
    let degraded: Bool
    // Partial availability and the origin of the timing sample are independent.
    // A failed range check must not discard a valid primary measurement.
    var secondary = false

    static func country(from trace: Data?) -> String? {
        guard let trace else { return nil }
        let matches = String(decoding: trace, as: UTF8.self).split(whereSeparator: \.isNewline)
            .filter { $0.hasPrefix("loc=") }.map { String($0.dropFirst(4)) }
        guard matches.count == 1, RouteCountry.regions.contains(matches[0]) else { return nil }
        return matches[0]
    }
}

/// Only scheduled attempts count. Keep failed attempts even when an immediate
/// retry succeeds. A partial response still works for routing, but is not clean.
struct RouteQuality: Equatable {
    private var outcomes: [Bool] = []
    var total: Int { outcomes.count }
    var clean: Int { outcomes.filter { $0 }.count }

    mutating func record(_ sample: RouteSample?, policy: RoutePolicy) {
        let passed: Bool
        if let sample, !sample.degraded {
            if case .only(let code) = policy { passed = sample.country == code }
            else { passed = true }
        } else { passed = false }
        outcomes.append(passed)
        if outcomes.count > 10 { outcomes.removeFirst() }
    }
}

/// A missing sample represents a failed check. Only this round can authorize a switch.
struct RouteSelection {
    typealias Samples = [String: RouteSample]
    let policy: RoutePolicy
    private(set) var current: String?
    private(set) var challenger: String?
    private var lastSwitch = -Double.infinity
    private var history: [String: [(time: TimeInterval, ms: Int, secondary: Bool)]] = [:]

    init(_ policy: RoutePolicy) { self.policy = policy }

    func eligible(_ routes: [AutoRoute]) -> [AutoRoute] {
        switch policy {
        case .only(let country): return routes.filter { $0.country == country || $0.observedCountry == country }
        case .group(let group): return routes.filter { $0.group == group }
        default: return routes
        }
    }

    private func accepts(_ sample: RouteSample?) -> Bool {
        guard let sample else { return false }
        if case .only(let country) = policy { return sample.country == country }
        return true
    }

    /// Check the current path first. Retry once before abandoning it.
    /// A cheap measurement alone can never put a new path in service.
    func measure(_ routes: [AutoRoute], deep: Bool, turn: Int,
                 check: ([AutoRoute], Set<String>) throws -> Samples,
                 retry: () -> Bool, invalidate: () -> Void = {}) rethrows -> Samples {
        let all = eligible(routes)
        func full(_ batch: [AutoRoute]) throws -> Samples {
            try check(batch, Set(batch.map(\.tag)))
        }
        // A long subscription must not delay the first connection until every
        // server has timed out. Check six at a time until a usable batch exists.
        func find(_ candidates: [AutoRoute], country: String? = nil) throws -> Samples {
            var pending = candidates[...]
            var results = Samples()
            while !pending.isEmpty {
                let batch = Array(pending.prefix(6))
                pending = pending.dropFirst(batch.count)
                results.merge(try full(batch)) { _, new in new }
                if results.values.contains(where: { accepts($0) && (country == nil || $0.country == country) }) { break }
            }
            return results
        }
        func replacement(_ candidates: [AutoRoute]) throws -> Samples {
            guard case .prefer(let code) = policy else { return try find(candidates) }
            let primary = candidates.filter { $0.country == code || $0.observedCountry == code }
            var results = try find(primary, country: code)
            if !results.values.contains(where: { $0.country == code }), !primary.isEmpty, retry() {
                results = try find(primary, country: code)
            }
            if results.values.contains(where: { $0.country == code }) { return results }
            let reserve = candidates.filter { $0.country != code && $0.observedCountry != code }
            results.merge(try find(reserve)) { _, new in new }
            return results
        }
        guard let active = all.first(where: { $0.tag == current }) else {
            return try replacement(all)
        }
        var result = try check([active], deep ? [active.tag] : [])
        if !accepts(result[active.tag]) {
            // Close a path with a mismatched or unverified exit immediately.
            if case .only = policy { invalidate() }
            if retry() { result = try full([active]) }
        }
        var others = all.filter { $0.tag != active.tag }
        guard accepts(result[active.tag]) else { return try replacement(others) }
        guard !others.isEmpty else { return result }
        if !deep && policy != .fastest {
            if case .prefer(let country) = policy, result[active.tag]?.country != country {
                let primary = others.filter { $0.country == country || $0.observedCountry == country }
                if !primary.isEmpty { others = primary }
            }
            others = [others.first { $0.tag == challenger } ?? others[turn % others.count]]
        }
        if others.count > 9 {
            // Keep each window for enough consecutive samples to compare medians.
            let offset = ((turn / 5) * 9) % others.count
            let window = Array(others[offset...] + others[..<offset])
            others = Array(window.prefix(9))
            if let challenger, let next = window.first(where: { $0.tag == challenger }),
               !others.contains(where: { $0.tag == challenger }) { others.append(next) }
        }
        let large = Set(others.filter { $0.tag == challenger }.map(\.tag))
        result.merge(try check(others, large)) { _, new in new }
        return result
    }

    mutating func choose(_ routes: [AutoRoute], _ samples: Samples, now: TimeInterval) -> AutoRoute? {
        let valid = eligible(routes).filter { accepts(samples[$0.tag]) }
        for route in routes {
            guard let sample = samples[route.tag] else {
                history[route.tag] = nil
                continue
            }
            var series = history[route.tag] ?? []
            if series.last?.secondary != sample.secondary { series.removeAll() }
            series.append((now, sample.ms, sample.secondary))
            history[route.tag] = Array(series.suffix(3))
        }
        func median(_ route: AutoRoute) -> Int? {
            guard let h = history[route.tag], h.count == 3, now - h[0].time <= 190,
                  let current, samples[current]?.secondary == h[0].secondary else { return nil }
            return h.map(\.ms).sorted()[1]
        }
        let active = valid.first { $0.tag == current }
        var pool = valid.filter { active != nil || samples[$0.tag]?.full == true }
        if case .prefer(let code) = policy {
            let primary = pool.filter { samples[$0.tag]?.country == code }
            if !primary.isEmpty { pool = primary }
        }
        var winner = pool.min {
            let lhs = samples[$0.tag]!, rhs = samples[$1.tag]!
            return lhs.degraded == rhs.degraded ? lhs.ms < rhs.ms : !lhs.degraded
        }
        if let active {
            var replacement: AutoRoute?
            if now - lastSwitch >= 300 {
                switch policy {
                case .prefer(let code):
                    if samples[active.tag]?.country != code, let best = winner, samples[best.tag]?.country == code {
                        replacement = best
                    }
                case .fastest:
                    if let base = median(active),
                       let best = pool.min(by: { (median($0) ?? Int.max) < (median($1) ?? Int.max) }),
                       let delay = median(best), base - delay >= 50, delay * 4 <= base * 3 {
                        replacement = best
                    }
                default: break
                }
            }
            if let next = replacement {
                if challenger != next.tag || samples[next.tag]?.full != true {
                    challenger = next.tag
                    return active
                }
                winner = next
            } else { winner = active }
        }
        challenger = nil
        if winner?.tag != current { lastSwitch = now }
        current = winner?.tag
        return winner
    }
}
