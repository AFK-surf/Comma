import Foundation

// MARK: - Step-Bounded Pure Reactive CIR-VM (128/128 parity with cirVm.ts & cir-v1-vectors.json)

struct CirEnv: Equatable, Sendable {
    var size: CirSize
    /// Quantized epoch milliseconds (injected; never reads wall clock inside pure VM).
    var nowMs: Double
    var state: CirState
    var item: CirValue = .null
    var index: Int = 0
    var eventValue: CirValue = .null
}

struct CirEvalResult: Equatable, Sendable {
    let value: CirValue
    let fuelUsed: Int
    let exhausted: Bool
}

struct CirHandlerOutcome: Equatable, Sendable {
    let nextState: CirState
    let stateChanged: Bool
    let copied: String?
    let request: String?
    let openUrl: String?
    let expand: Bool
    let refresh: Bool
    let fuelUsed: Int
    let exhausted: Bool
}

enum CirVM {
    private static let strictDecRegex = try! NSRegularExpression(
        pattern: #"^[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?$"#
    )
    private static let isoDateRegex = try! NSRegularExpression(
        pattern: #"^(\d{4})-(\d{2})-(\d{2})(?:[T ](\d{2}):(\d{2})(?::(\d{2})(?:\.(\d{1,9}))?)?(Z|[+-]\d{2}:?\d{2})?)?$"#
    )
    /// ES whitespace characters including BOM (`U+FEFF`).
    private static let esWhitespace: CharacterSet = {
        var set = CharacterSet.whitespacesAndNewlines
        set.insert(Unicode.Scalar(0xFEFF)!)
        set.insert(Unicode.Scalar(0x00A0)!)
        set.insert(Unicode.Scalar(0x3000)!)
        return set
    }()
    private static let posixLocale = Locale(identifier: "en_US_POSIX")

    // MARK: - Coercions & Formatting

    static func toNum(_ v: CirValue) -> Double {
        switch v {
        case .number(let n): return n.isFinite ? n : 0
        case .bool(let b): return b ? 1 : 0
        case .string(let s):
            let t = s.trimmingCharacters(in: esWhitespace)
            guard !t.isEmpty else { return 0 }
            let range = NSRange(t.startIndex..., in: t)
            guard strictDecRegex.firstMatch(in: t, range: range) != nil,
                  let d = Double(t), d.isFinite else { return 0 }
            return d == 0 ? 0 : d
        default:
            return 0
        }
    }

    static func toBool(_ v: CirValue) -> Bool {
        switch v {
        case .null: return false
        case .bool(let b): return b
        case .number(let n): return n.isFinite && n != 0
        case .string(let s): return !s.isEmpty
        case .array(let a): return !a.isEmpty
        case .object(let o): return !o.isEmpty
        }
    }

    /// Exact JS-compatible finite number stringification without premature scientific notation on 13-17 digit values.
    static func toStr(_ v: CirValue) -> String {
        switch v {
        case .null: return ""
        case .string(let s): return s
        case .bool(let b): return b ? "true" : "false"
        case .number(let n):
            guard n.isFinite else { return "0" }
            if n == 0 { return "0" }
            if n == floor(n), abs(n) <= 9_007_199_254_740_991 {
                return String(Int64(n))
            }
            if abs(n) >= 1e12 {
                // Avoid %.12g scientific notation for values like 1234567890123.456
                let raw = String(n)
                return raw == "-0" ? "0" : raw
            }
            return formatFiniteNumber(n)
        default:
            return ""
        }
    }

    static func formatFiniteNumber(_ n: Double) -> String {
        guard n.isFinite else { return "0" }
        let cleaned = cleanNum(n)
        if cleaned == 0 { return "0" }
        if cleaned == floor(cleaned), abs(cleaned) <= 9_007_199_254_740_991 {
            return String(Int64(cleaned))
        }
        if abs(cleaned) >= 1e12 {
            let raw = String(cleaned)
            return raw == "-0" ? "0" : raw
        }
        let formatted = String(format: "%.12g", locale: posixLocale, cleaned)
        return formatted == "-0" ? "0" : formatted
    }

    static func cleanNum(_ n: Double) -> Double {
        guard n.isFinite else { return 0 }
        if n == 0 { return 0 }
        if n == floor(n), abs(n) <= 9_007_199_254_740_991 { return n }
        if abs(n) < 1e12 {
            let s = String(format: "%.12g", locale: posixLocale, n)
            if let d = Double(s), d.isFinite { return d == 0 ? 0 : d }
        }
        return n
    }

    /// JS `Math.round(x)` semantics: rounds half toward `+∞` (e.g. `-2.5 -> -2`, `2.5 -> 3`, `0.49999999999999994 -> 0`).
    static func jsRound(_ x: Double) -> Double {
        guard x.isFinite else { return 0 }
        if abs(x) >= 4_503_599_627_370_496.0 { return x } // 2^52: already exact integer
        if x >= -0.5 && x < 0 { return 0 }
        let f = floor(x)
        let r = (x - f >= 0.5) ? (f + 1.0) : f
        return r == 0 ? 0 : r
    }

    static func formatNum(_ val: CirValue, decimals: CirValue? = nil) -> String {
        let n = cleanNum(toNum(val))
        if let decimals, !decimals.isNull {
            let d = CirSafeInt.clamped(toNum(decimals), min: 0, max: 6)
            if d == 0 {
                let r = jsRound(n)
                if abs(r) < 1e21 {
                    return String(format: "%.0f", locale: posixLocale, r == 0 ? 0 : r)
                }
                return String(r)
            }
            let factor = pow(10.0, Double(d))
            let rounded: Double
            if abs(n) >= 4_503_599_627_370_496.0 || !factor.isFinite || abs(n) * factor >= 4_503_599_627_370_496.0 {
                rounded = n
            } else {
                rounded = jsRound(n * factor) / factor
            }
            let clean = rounded == 0 ? 0 : rounded
            return String(format: "%.\(d)f", locale: posixLocale, clean)
        }
        return formatFiniteNumber(n)
    }

    /// Deterministic relative time formatting against `nowMs`.
    /// Truncates second difference toward zero before checking `0` / direction (e.g. `relTime(500)` at `now=0` -> `"just now"`).
    static func formatRelTime(_ target: CirValue, nowMs: Double) -> String {
        let targetMs: Double?
        switch target {
        case .number(let n) where n.isFinite:
            targetMs = n
        case .string(let s) where !s.trimmingCharacters(in: esWhitespace).isEmpty:
            targetMs = parseIsoMs(s)
        default:
            targetMs = nil
        }
        guard let targetMs, targetMs.isFinite, nowMs.isFinite else { return "" }
        let rawSec = (nowMs - targetMs) / 1000.0
        guard rawSec.isFinite else { return "" }
        let diffSec = CirSafeInt.clamped(rawSec, min: -Int.max, max: Int.max)
        if diffSec < 0 {
            let aheadSec = -diffSec
            if aheadSec < 60 { return "in <1m" }
            if aheadSec < 3600 { return "in \(aheadSec / 60)m" }
            if aheadSec < 86400 { return "in \(aheadSec / 3600)h" }
            return "in \(aheadSec / 86400)d"
        }
        if diffSec < 60 { return "just now" }
        if diffSec < 3600 { return "\(diffSec / 60)m ago" }
        if diffSec < 86400 { return "\(diffSec / 3600)h ago" }
        return "\(diffSec / 86400)d ago"
    }

    static func parseIsoMs(_ raw: String) -> Double? {
        let s = raw.trimmingCharacters(in: esWhitespace)
        let ns = s as NSString
        guard let m = isoDateRegex.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        func group(_ i: Int) -> String? {
            let r = m.range(at: i)
            return r.location != NSNotFound ? ns.substring(with: r) : nil
        }
        guard let ys = group(1), let ms = group(2), let ds = group(3),
              let year = Int(ys), let month = Int(ms), let day = Int(ds),
              isValidCalendarDate(year: year, month: month, day: day) else { return nil }
        let hour = group(4).flatMap(Int.init) ?? 0
        let minute = group(5).flatMap(Int.init) ?? 0
        let second = group(6).flatMap(Int.init) ?? 0
        guard hour <= 23, minute <= 59, second <= 59 else { return nil }
        let fracMs: Int
        if let f = group(7) {
            let padded = String(f.prefix(3)).padding(toLength: 3, withPad: "0", startingAt: 0)
            fracMs = Int(padded) ?? 0
        } else {
            fracMs = 0
        }
        var tzOffsetMin = 0
        if let tz = group(8), tz != "Z" {
            let sign = tz.hasPrefix("-") ? -1 : 1
            let digits = tz.dropFirst().replacingOccurrences(of: ":", with: "")
            guard digits.count == 4,
                  let tzh = Int(digits.prefix(2)),
                  let tzm = Int(digits.suffix(2)),
                  tzh <= 23, tzm <= 59 else { return nil }
            tzOffsetMin = sign * (tzh * 60 + tzm)
        }
        var comps = DateComponents()
        comps.calendar = Calendar(identifier: .gregorian)
        comps.timeZone = TimeZone(secondsFromGMT: 0)
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = hour
        comps.minute = minute
        comps.second = second
        guard let date = comps.date else { return nil }
        let utcMs = date.timeIntervalSince1970 * 1000.0 + Double(fracMs)
        return utcMs - Double(tzOffsetMin) * 60_000.0
    }

    private static func isValidCalendarDate(year: Int, month: Int, day: Int) -> Bool {
        guard (1...12).contains(month), day >= 1 else { return false }
        let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
        let maxD = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
        return day <= maxD
    }

    // MARK: - Expression Evaluator

    private struct FuelExhausted: Error {}

    static func evalExpr(
        _ payload: CirPayload,
        expr: CirExprRef,
        env: CirEnv,
        maxFuel: Int = CirLimits.maxFuel
    ) -> CirEvalResult {
        var fuel = 0
        var activeRefs = Set<Int>()

        func consume(_ cost: Int = 1) throws {
            fuel += cost
            if fuel > maxFuel { throw FuelExhausted() }
        }

        func evalByRefOrInline(_ refVal: CirValue, subItem: CirValue, subIndex: Int, depth: Int) throws -> CirValue {
            if case .number(let n) = refVal, let idx = CirSafeInt.exactIndex(n, upperBound: payload.exprs.count) {
                if activeRefs.contains(idx) { return .null }
                activeRefs.insert(idx)
                defer { activeRefs.remove(idx) }
                return try evalNode(payload.exprs[idx], item: subItem, index: subIndex, depth: depth + 1)
            }
            return try evalNode(refVal, item: subItem, index: subIndex, depth: depth + 1)
        }

        func evalNode(_ node: CirValue, item: CirValue, index: Int, depth: Int) throws -> CirValue {
            try consume(1)
            if depth > CirLimits.maxExprDepth { return .null }
            switch node {
            case .null, .bool, .string: return node
            case .number(let n): return .number(n.isFinite ? n : 0)
            case .object: return .null
            case .array(let arr):
                guard let op = arr.first?.stringValue else { return .null }
                func ev(_ i: Int) throws -> CirValue {
                    guard i < arr.count else { return .null }
                    return try evalNode(arr[i], item: item, index: index, depth: depth + 1)
                }

                switch op {
                // Constants & reads
                case "const":
                    guard arr.count >= 2, case .number(let n) = arr[1],
                          let idx = CirSafeInt.exactIndex(n, upperBound: payload.consts.count) else { return .null }
                    return payload.consts[idx]
                case "ref":
                    guard arr.count >= 2, case .number(let n) = arr[1],
                          let idx = CirSafeInt.exactIndex(n, upperBound: payload.exprs.count),
                          !activeRefs.contains(idx) else { return .null }
                    activeRefs.insert(idx)
                    defer { activeRefs.remove(idx) }
                    return try evalNode(payload.exprs[idx], item: item, index: index, depth: depth + 1)
                case "state":
                    guard arr.count >= 2, let key = arr[1].stringValue, CirSecurity.isValidStateKey(key) else { return .null }
                    return env.state[key] ?? .null
                case "hasState":
                    guard arr.count >= 2, let key = arr[1].stringValue, CirSecurity.isValidStateKey(key) else { return .bool(false) }
                    return .bool(env.state[key] != nil)
                case "data":
                    var cur: CirValue = .object(payload.data)
                    for i in 1..<arr.count {
                        let seg = arr[i]
                        let keyVal: CirValue
                        if case .array = seg {
                            keyVal = try evalNode(seg, item: item, index: index, depth: depth + 1)
                        } else if case .string = seg {
                            keyVal = seg
                        } else if case .number = seg {
                            keyVal = seg
                        } else {
                            keyVal = .null
                        }
                        if case .string(let s) = keyVal, CirSecurity.isForbiddenKey(s) { return .null }
                        cur = safeGet(cur, key: keyVal)
                        if cur.isNull { return .null }
                    }
                    return cur
                case "env":
                    guard arr.count >= 2, let which = arr[1].stringValue else { return .null }
                    if which == "size" { return .string(env.size.rawValue) }
                    if which == "now" { return .number(env.nowMs) }
                    if which == "event" { return env.eventValue }
                    return .null
                case "item":
                    return item
                case "index":
                    return .number(Double(index))

                // Arithmetic
                case "plus":
                    let a = try ev(1), b = try ev(2)
                    if case .string = a {
                        return try boundedPlusStrings(a, b, consume: consume)
                    }
                    if case .string = b {
                        return try boundedPlusStrings(a, b, consume: consume)
                    }
                    return .number(cleanNum(toNum(a) + toNum(b)))
                case "orVal":
                    let a = try ev(1)
                    return toBool(a) ? a : try ev(2)
                case "andVal":
                    let a = try ev(1)
                    return toBool(a) ? try ev(2) : a
                case "add":
                    var acc = toNum(try ev(1))
                    if arr.count > 2 {
                        for i in 2..<arr.count { acc = cleanNum(acc + toNum(try ev(i))) }
                    }
                    return .number(acc)
                case "sub":
                    return .number(cleanNum(toNum(try ev(1)) - toNum(try ev(2))))
                case "mul":
                    var acc = toNum(try ev(1))
                    if arr.count > 2 {
                        for i in 2..<arr.count { acc = cleanNum(acc * toNum(try ev(i))) }
                    }
                    return .number(acc)
                case "div":
                    let a = toNum(try ev(1)), b = toNum(try ev(2))
                    return .number(b == 0 ? 0 : cleanNum(a / b))
                case "mod":
                    let a = toNum(try ev(1)), b = toNum(try ev(2))
                    return .number(b == 0 ? 0 : cleanNum(a.truncatingRemainder(dividingBy: b)))
                case "neg":
                    return .number(cleanNum(-toNum(try ev(1))))
                case "abs":
                    return .number(cleanNum(abs(toNum(try ev(1)))))
                case "floor":
                    return .number(cleanNum(floor(toNum(try ev(1)))))
                case "ceil":
                    return .number(cleanNum(ceil(toNum(try ev(1)))))
                case "round":
                    let a = toNum(try ev(1))
                    if arr.count >= 3 {
                        let d = CirSafeInt.clamped(toNum(try ev(2)), min: 0, max: 6)
                        let f = pow(10.0, Double(d))
                        if abs(a) >= 4_503_599_627_370_496.0 || abs(a) * f >= 4_503_599_627_370_496.0 {
                            return .number(cleanNum(a))
                        }
                        return .number(cleanNum(jsRound(a * f) / f))
                    }
                    return .number(cleanNum(jsRound(a)))

                // Comparison & logic
                case "eq":
                    let a = try ev(1), b = try ev(2)
                    let na = (arr.count >= 3 && isSizeEnv(arr[2]) && a == .string("regular")) ? .string("small") : a
                    let nb = (arr.count >= 2 && isSizeEnv(arr[1]) && b == .string("regular")) ? .string("small") : b
                    return .bool(deepEqual(na, nb))
                case "neq":
                    let a = try ev(1), b = try ev(2)
                    let na = (arr.count >= 3 && isSizeEnv(arr[2]) && a == .string("regular")) ? .string("small") : a
                    let nb = (arr.count >= 2 && isSizeEnv(arr[1]) && b == .string("regular")) ? .string("small") : b
                    return .bool(!deepEqual(na, nb))
                case "lt": return .bool(compare(try ev(1), try ev(2)) < 0)
                case "lte": return .bool(compare(try ev(1), try ev(2)) <= 0)
                case "gt": return .bool(compare(try ev(1), try ev(2)) > 0)
                case "gte": return .bool(compare(try ev(1), try ev(2)) >= 0)
                case "not": return .bool(!toBool(try ev(1)))
                case "and":
                    var last: CirValue = .bool(true)
                    for i in 1..<arr.count {
                        last = try ev(i)
                        if !toBool(last) { return .bool(false) }
                    }
                    return .bool(toBool(last))
                case "or":
                    for i in 1..<arr.count {
                        if toBool(try ev(i)) { return .bool(true) }
                    }
                    return .bool(false)
                case "if":
                    return toBool(try ev(1)) ? try ev(2) : try ev(3)
                case "coalesce":
                    for i in 1..<arr.count {
                        let v = try ev(i)
                        if !v.isNull { return v }
                    }
                    return .null

                // Strings & formatting
                case "concat":
                    var out: [Unicode.Scalar] = []
                    for i in 1..<arr.count {
                        let piece = toStr(try ev(i))
                        if piece.isEmpty { continue }
                        let scalars = Array(piece.unicodeScalars)
                        try consume(max(1, (scalars.count + 255) / 256))
                        let rem = CirLimits.maxConcatChars - out.count
                        if scalars.count >= rem {
                            out.append(contentsOf: scalars.prefix(rem))
                            return .string(String(String.UnicodeScalarView(out)))
                        }
                        out.append(contentsOf: scalars)
                    }
                    return .string(String(String.UnicodeScalarView(out)))
                case "lower":
                    return .string(toStr(try ev(1)).lowercased(with: Self.posixLocale))
                case "upper":
                    return .string(toStr(try ev(1)).uppercased(with: Self.posixLocale))
                case "trim":
                    return .string(toStr(try ev(1)).trimmingCharacters(in: esWhitespace))
                case "includes":
                    let hay = try ev(1), needle = try ev(2)
                    if case .array(let xs) = hay {
                        let lim = min(xs.count, CirLimits.maxListItems)
                        for i in 0..<lim {
                            try consume(1)
                            if deepEqual(xs[i], needle) { return .bool(true) }
                        }
                        return .bool(false)
                    }
                    let needleStr = toStr(needle)
                    if needleStr.isEmpty { return .bool(true) }
                    return .bool(toStr(hay).contains(needleStr))
                case "len":
                    let target = try ev(1)
                    switch target {
                    case .string(let s): return .number(Double(s.unicodeScalars.count))
                    case .array(let a): return .number(Double(a.count))
                    case .object(let o): return .number(Double(o.count))
                    default: return .number(0)
                    }
                case "relTime":
                    return .string(formatRelTime(try ev(1), nowMs: env.nowMs))
                case "fmtNum":
                    let val = try ev(1)
                    let dec = arr.count >= 3 ? try ev(2) : nil
                    return .string(formatNum(val, decimals: dec))
                case "slice":
                    let target = try ev(1)
                    let startNum = toNum(try ev(2))
                    let endVal: CirValue? = arr.count >= 4 ? try ev(3) : nil
                    let endNum: Double? = (endVal == nil || endVal!.isNull) ? nil : toNum(endVal!)
                    switch target {
                    case .string(let s):
                        let scalars = Array(s.unicodeScalars)
                        let (lo, hi) = clampSliceBounds(count: scalars.count, start: startNum, end: endNum)
                        return .string(String(String.UnicodeScalarView(scalars[lo..<hi])))
                    case .array(let a):
                        let (lo, hi) = clampSliceBounds(count: a.count, start: startNum, end: endNum)
                        let sliced = Array(a[lo..<hi].prefix(CirLimits.maxListItems))
                        return .array(sliced)
                    default:
                        return .string("")
                    }

                // Collection ops (bounded <= 256)
                case "get":
                    return safeGet(try ev(1), key: try ev(2))
                case "count":
                    let target = try ev(1)
                    switch target {
                    case .array(let a): return .number(Double(min(a.count, CirLimits.maxListItems)))
                    case .string(let s): return .number(Double(s.unicodeScalars.count))
                    default: return .number(0)
                    }
                case "sum":
                    guard case .array(let xs) = try ev(1) else { return .number(0) }
                    let lim = min(xs.count, CirLimits.maxListItems)
                    var total = 0.0
                    for i in 0..<lim {
                        try consume(1)
                        total = cleanNum(total + toNum(xs[i]))
                    }
                    return .number(total)
                case "min":
                    if arr.count >= 3 {
                        let a = toNum(try ev(1)), b = toNum(try ev(2))
                        return .number(a < b ? a : b)
                    }
                    guard case .array(let xs) = try ev(1), !xs.isEmpty else { return .null }
                    let lim = min(xs.count, CirLimits.maxListItems)
                    var best = toNum(xs[0])
                    for i in 1..<lim {
                        try consume(1)
                        let cur = toNum(xs[i])
                        if cur < best { best = cur }
                    }
                    return .number(best)
                case "max":
                    if arr.count >= 3 {
                        let a = toNum(try ev(1)), b = toNum(try ev(2))
                        return .number(a > b ? a : b)
                    }
                    guard case .array(let xs) = try ev(1), !xs.isEmpty else { return .null }
                    let lim = min(xs.count, CirLimits.maxListItems)
                    var best = toNum(xs[0])
                    for i in 1..<lim {
                        try consume(1)
                        let cur = toNum(xs[i])
                        if cur > best { best = cur }
                    }
                    return .number(best)
                case "filter":
                    guard case .array(let xs) = try ev(1), arr.count >= 3 else { return .array([]) }
                    let pred = arr[2]
                    let lim = min(xs.count, CirLimits.maxListItems)
                    var out: [CirValue] = []
                    for i in 0..<lim {
                        try consume(1)
                        if toBool(try evalByRefOrInline(pred, subItem: xs[i], subIndex: i, depth: depth)) {
                            out.append(xs[i])
                        }
                    }
                    return .array(out)
                case "map":
                    guard case .array(let xs) = try ev(1), arr.count >= 3 else { return .array([]) }
                    let mapper = arr[2]
                    let lim = min(xs.count, CirLimits.maxListItems)
                    var out: [CirValue] = []
                    out.reserveCapacity(lim)
                    for i in 0..<lim {
                        try consume(1)
                        out.append(try evalByRefOrInline(mapper, subItem: xs[i], subIndex: i, depth: depth))
                    }
                    return .array(out)
                case "sortBy":
                    guard case .array(let xs) = try ev(1), arr.count >= 3 else { return .array([]) }
                    let keyExpr = arr[2]
                    let desc = arr.count >= 4 ? toStr(try ev(3)) == "desc" : false
                    let lim = min(xs.count, CirLimits.maxListItems)
                    var keyed: [(el: CirValue, key: CirValue, idx: Int)] = []
                    keyed.reserveCapacity(lim)
                    for i in 0..<lim {
                        try consume(1)
                        let k = try evalByRefOrInline(keyExpr, subItem: xs[i], subIndex: i, depth: depth)
                        keyed.append((xs[i], k, i))
                    }
                    keyed.sort { a, b in
                        let cmp = compare(a.key, b.key)
                        if cmp != 0 { return desc ? cmp > 0 : cmp < 0 }
                        return a.idx < b.idx
                    }
                    return .array(keyed.map(\.el))
                default:
                    return .null
                }
            }
        }

        do {
            let target: CirValue
            switch expr {
            case .index(let idx):
                guard idx >= 0, idx < payload.exprs.count else {
                    return CirEvalResult(value: .null, fuelUsed: 1, exhausted: false)
                }
                activeRefs.insert(idx)
                target = payload.exprs[idx]
            case .inline(let v):
                target = v
            }
            let value = try evalNode(target, item: env.item, index: env.index, depth: 0)
            return CirEvalResult(value: value, fuelUsed: fuel, exhausted: false)
        } catch is FuelExhausted {
            return CirEvalResult(value: .null, fuelUsed: fuel, exhausted: true)
        } catch {
            return CirEvalResult(value: .null, fuelUsed: fuel, exhausted: false)
        }
    }

    // MARK: - Handler Execution

    static func runHandler(
        _ payload: CirPayload,
        handlerIndex: Int,
        env: CirEnv,
        maxFuel: Int = CirLimits.maxFuel
    ) -> CirHandlerOutcome {
        guard handlerIndex >= 0, handlerIndex < payload.handlers.count else {
            return CirHandlerOutcome(
                nextState: env.state, stateChanged: false,
                copied: nil, request: nil, openUrl: nil, expand: false, refresh: false,
                fuelUsed: 0, exhausted: false
            )
        }
        let ops = payload.handlers[handlerIndex]
        var curState = env.state
        var stateChanged = false
        var copied: String?
        var request: String?
        var openUrl: String?
        var expand = false
        var refresh = false
        var fuelUsed = 0

        func abortExhausted() -> CirHandlerOutcome {
            CirHandlerOutcome(
                nextState: env.state, stateChanged: false,
                copied: nil, request: nil, openUrl: nil, expand: false, refresh: false,
                fuelUsed: fuelUsed, exhausted: true
            )
        }

        for rawOp in ops {
            guard case .array(let op) = rawOp, let name = op.first?.stringValue else { continue }
            if maxFuel - fuelUsed <= 0 { return abortExhausted() }
            var stepEnv = env
            stepEnv.state = curState

            func evalArg(_ raw: CirValue) -> CirEvalResult {
                let rem = maxFuel - fuelUsed
                if rem <= 0 { return CirEvalResult(value: .null, fuelUsed: 0, exhausted: true) }
                let res = evalExpr(payload, expr: CirExprRef.parse(raw), env: stepEnv, maxFuel: rem)
                fuelUsed += res.fuelUsed
                return res
            }

            switch name {
            case "set":
                guard op.count >= 3, let key = op[1].stringValue, CirSecurity.isValidStateKey(key) else { break }
                let res = evalArg(op[2])
                if res.exhausted { return abortExhausted() }
                let prev = curState[key]
                if prev == nil || !deepEqual(prev!, res.value) {
                    var candidate = curState
                    candidate[key] = res.value
                    if !CirSecurity.isStateWithinBudget(candidate) { return abortExhausted() }
                    curState = candidate
                    stateChanged = true
                }
            case "toggle":
                guard op.count >= 2, let key = op[1].stringValue, CirSecurity.isValidStateKey(key) else { break }
                fuelUsed += 1
                if fuelUsed > maxFuel { return abortExhausted() }
                let prev = curState[key] ?? .bool(false)
                var candidate = curState
                candidate[key] = .bool(!toBool(prev))
                if !CirSecurity.isStateWithinBudget(candidate) { return abortExhausted() }
                curState = candidate
                stateChanged = true
            case "inc":
                guard op.count >= 3, let key = op[1].stringValue, CirSecurity.isValidStateKey(key) else { break }
                let deltaRes = evalArg(op[2])
                if deltaRes.exhausted { return abortExhausted() }
                let cur = toNum(curState[key] ?? .number(0))
                var nextVal = cleanNum(cur + toNum(deltaRes.value))
                if op.count >= 4, !op[3].isNull {
                    let minRes = evalArg(op[3])
                    if minRes.exhausted { return abortExhausted() }
                    if !minRes.value.isNull { nextVal = max(toNum(minRes.value), nextVal) }
                }
                if op.count >= 5, !op[4].isNull {
                    let maxRes = evalArg(op[4])
                    if maxRes.exhausted { return abortExhausted() }
                    if !maxRes.value.isNull { nextVal = min(toNum(maxRes.value), nextVal) }
                }
                nextVal = cleanNum(nextVal)
                if curState[key] != .number(nextVal) {
                    var candidate = curState
                    candidate[key] = .number(nextVal)
                    if !CirSecurity.isStateWithinBudget(candidate) { return abortExhausted() }
                    curState = candidate
                    stateChanged = true
                }
            case "copy":
                guard op.count >= 2 else { break }
                let res = evalArg(op[1])
                if res.exhausted { return abortExhausted() }
                let text = String(toStr(res.value).unicodeScalars.prefix(4000))
                if !text.isEmpty { copied = text }
            case "request":
                guard op.count >= 2 else { break }
                let res = evalArg(op[1])
                if res.exhausted { return abortExhausted() }
                let text = String(toStr(res.value).trimmingCharacters(in: esWhitespace).unicodeScalars.prefix(4000))
                if !text.isEmpty { request = text }
            case "openUrl":
                guard op.count >= 2 else { break }
                let res = evalArg(op[1])
                if res.exhausted { return abortExhausted() }
                let url = toStr(res.value)
                if CirSecurity.isSafeHttpsUrl(url) { openUrl = url }
            case "expand":
                fuelUsed += 1
                if fuelUsed > maxFuel { return abortExhausted() }
                expand = true
            case "refresh":
                fuelUsed += 1
                if fuelUsed > maxFuel { return abortExhausted() }
                refresh = true
            default:
                break
            }
        }

        return CirHandlerOutcome(
            nextState: stateChanged ? curState : env.state,
            stateChanged: stateChanged,
            copied: copied,
            request: request,
            openUrl: openUrl,
            expand: expand,
            refresh: refresh,
            fuelUsed: fuelUsed,
            exhausted: false
        )
    }

    // MARK: - State Lifecycle

    static func initState(_ payload: CirPayload, savedState: [String: CirValue]? = nil) -> CirState {
        var out: CirState = [:]
        var count = 0
        for (key, slot) in payload.state {
            guard count < CirLimits.maxStateKeys, CirSecurity.isValidStateKey(key) else { continue }
            if let initVal = slot.initValue {
                out[key] = initVal
            }
            count += 1
        }
        if let savedState {
            for (key, raw) in savedState {
                guard CirSecurity.isValidStateKey(key), let slot = payload.state[key], slot.persist else { continue }
                if matchesSlotType(raw, slot.type) {
                    out[key] = raw
                }
            }
        }
        return out
    }

    /// Incrementally merges newly declared slots when `payload` updates without clobbering user edits
    /// or non-persistable ephemeral slots (`persist: false`).
    static func mergeUpdatedPayload(_ payload: CirPayload, existing: CirState) -> CirState {
        var out: CirState = [:]
        var count = 0
        for (key, slot) in payload.state {
            guard count < CirLimits.maxStateKeys, CirSecurity.isValidStateKey(key) else { continue }
            if let prev = existing[key], matchesSlotType(prev, slot.type) {
                out[key] = prev
            } else if let initVal = slot.initValue {
                out[key] = initVal
            }
            count += 1
        }
        return out
    }

    static func persistableState(_ payload: CirPayload, state: CirState) -> CirState {
        var out: CirState = [:]
        for (key, val) in state {
            guard CirSecurity.isValidStateKey(key) else { continue }
            if let slot = payload.state[key], !slot.persist { continue }
            out[key] = val
        }
        return out
    }

    // MARK: - Helpers

    private static func matchesSlotType(_ value: CirValue, _ type: CirSlotType) -> Bool {
        if value.isNull || type == .any { return true }
        switch (type, value) {
        case (.string, .string): return true
        case (.number, .number(let n)): return n.isFinite
        case (.boolean, .bool): return true
        case (.array, .array): return true
        case (.object, .object): return true
        default: return false
        }
    }

    private static func safeGet(_ target: CirValue, key: CirValue) -> CirValue {
        switch target {
        case .array(let xs):
            let rawIdx = toNum(key)
            guard rawIdx.isFinite else { return .null }
            let trunc = rawIdx.rounded(.towardZero)
            guard trunc >= 0, trunc < Double(xs.count), let idx = Int(exactly: trunc) else { return .null }
            return xs[idx]
        case .object(let dict):
            let k = toStr(key)
            guard !k.isEmpty, !CirSecurity.isForbiddenKey(k) else { return .null }
            return dict[k] ?? .null
        default:
            return .null
        }
    }

    static func deepEqual(_ a: CirValue, _ b: CirValue, depth: Int = 0) -> Bool {
        if depth > 16 { return false }
        switch (a, b) {
        case (.null, .null): return true
        case (.bool(let x), .bool(let y)): return x == y
        case (.number(let x), .number(let y)): return x == y
        case (.string(let x), .string(let y)): return x.unicodeScalars.elementsEqual(y.unicodeScalars)
        case (.array(let x), .array(let y)):
            guard x.count == y.count else { return false }
            return zip(x, y).allSatisfy { deepEqual($0, $1, depth: depth + 1) }
        case (.object(let x), .object(let y)):
            guard x.count == y.count else { return false }
            for (k, v) in x {
                guard let yv = y[k], deepEqual(v, yv, depth: depth + 1) else { return false }
            }
            return true
        default:
            return false
        }
    }

    private static func compare(_ a: CirValue, _ b: CirValue) -> Int {
        if deepEqual(a, b) { return 0 }
        if a.isNull { return -1 }
        if b.isNull { return 1 }
        switch (a, b) {
        case (.number(let x), .number(let y)): return x < y ? -1 : (x > y ? 1 : 0)
        case (.string(let x), .string(let y)): return compareCodePoints(x, y)
        case (.bool(let x), .bool(let y)): return x == y ? 0 : (x ? 1 : -1)
        default: return compareCodePoints(toStr(a), toStr(b))
        }
    }

    private static func compareCodePoints(_ a: String, _ b: String) -> Int {
        var ia = a.unicodeScalars.startIndex
        var ib = b.unicodeScalars.startIndex
        while ia < a.unicodeScalars.endIndex && ib < b.unicodeScalars.endIndex {
            let ca = a.unicodeScalars[ia].value
            let cb = b.unicodeScalars[ib].value
            if ca != cb { return ca < cb ? -1 : 1 }
            ia = a.unicodeScalars.index(after: ia)
            ib = b.unicodeScalars.index(after: ib)
        }
        if ia < a.unicodeScalars.endIndex { return 1 }
        if ib < b.unicodeScalars.endIndex { return -1 }
        return 0
    }

    /// String `+` operator fuel billing matches `cirVm.ts` (`Math.max(1, Math.ceil((ca.length + cb.length) / 256))`).
    private static func boundedPlusStrings(_ a: CirValue, _ b: CirValue, consume: (Int) throws -> Void) throws -> CirValue {
        let sa = toStr(a)
        let sb = toStr(b)
        let ca = Array(sa.unicodeScalars)
        let cb = Array(sb.unicodeScalars)
        let total = ca.count + cb.count
        try consume(max(1, (total + 255) / 256))
        if total > CirLimits.maxConcatChars {
            var out: [Unicode.Scalar] = []
            out.reserveCapacity(CirLimits.maxConcatChars)
            for ch in ca where out.count < CirLimits.maxConcatChars { out.append(ch) }
            for ch in cb where out.count < CirLimits.maxConcatChars { out.append(ch) }
            return .string(String(String.UnicodeScalarView(out)))
        }
        return .string(sa + sb)
    }

    private static func clampSliceBounds(count: Int, start: Double, end: Double?) -> (Int, Int) {
        let sRaw = CirSafeInt.clamped(start, min: -count, max: count)
        let s = sRaw < 0 ? max(0, count + sRaw) : min(count, sRaw)
        let e: Int
        if let end {
            let eRaw = CirSafeInt.clamped(end, min: -count, max: count)
            e = eRaw < 0 ? max(0, count + eRaw) : min(count, eRaw)
        } else {
            e = count
        }
        return (s, max(s, e))
    }

    private static func isSizeEnv(_ expr: CirValue) -> Bool {
        guard case .array(let arr) = expr, arr.count >= 2 else { return false }
        return arr[0] == .string("env") && arr[1] == .string("size")
    }
}
