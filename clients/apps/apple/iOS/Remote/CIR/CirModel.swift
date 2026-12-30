import Foundation
import Darwin

// MARK: - CIR v1 Constants (aligned with clients/packages/chat-contract/src/dynamic-ui/cir.ts)

enum CirLimits {
    static let format = "cir/1"
    static let version = 6
    static let maxFuel = 4096
    static let maxNodes = 500
    static let maxDepth = 20
    static let maxListItems = 256
    static let maxSvgShapes = 64
    static let maxStateKeys = 128
    static let maxStateBytes = 32_768
    static let maxConstsDataBytes = 131_072
    static let maxRenderedNodes = 2048
    static let maxExprs = 1024
    static let maxExprDepth = 24
    static let maxHandlers = 256
    static let maxHandlerOps = 32
    static let maxConsts = 1024
    static let maxConcatChars = 16_384
    static let maxSvgTransformLength = 128
}

// MARK: - Safe Numeric / Index Conversion (zero Int(Double) overflow traps)

enum CirSafeInt {
    /// Returns an exact `Int` if `d` is finite and representable as an integer without rounding or overflow.
    static func exact(_ d: Double) -> Int? {
        guard d.isFinite else { return nil }
        return Int(exactly: d)
    }

    /// Returns an exact index in `0..<upperBound`, or `nil` if non-integer, negative, or out of bounds.
    static func exactIndex(_ d: Double, upperBound: Int) -> Int? {
        guard upperBound > 0, let i = exact(d), i >= 0, i < upperBound else { return nil }
        return i
    }

    /// Truncates `d` toward zero and clamps in the `Double` domain before converting to `Int`.
    /// Never traps on `1e20`, `-1e20`, `NaN`, or `±infinity`.
    static func clamped(_ d: Double, min lo: Int, max hi: Int) -> Int {
        guard lo <= hi else { return lo }
        guard d.isFinite else {
            if d.isNaN { return lo }
            return d > 0 ? hi : lo
        }
        let trunc = d.rounded(.towardZero)
        let loD = Double(lo)
        let hiD = Double(hi)
        if trunc <= loD { return lo }
        if trunc >= hiD { return hi }
        return Int(trunc)
    }
}

// MARK: - Core Types

enum CirClock: String, Equatable, Sendable {
    case none
    case oneMinute = "1m"
    case oneSecond = "1s"
}

enum CirSize: String, Equatable, Hashable, Sendable, CaseIterable {
    case small
    case medium
    case large
    case expanded
    case chat

    var isTile: Bool {
        switch self {
        case .small, .medium, .large: true
        case .expanded, .chat: false
        }
    }

    init?(wire: String) {
        if wire == "regular" {
            self = .small
        } else if let matched = CirSize(rawValue: wire) {
            self = matched
        } else {
            return nil
        }
    }
}

enum CirSlotType: String, Equatable, Sendable {
    case string, number, boolean, array, object, any
}

/// Strictly typed JSON value for CIR-VM evaluation with Sendable conformance.
enum CirValue: Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([CirValue])
    case object([String: CirValue])

    static func from(json: Any?) -> CirValue {
        guard let json, !(json is NSNull) else { return .null }
        if let num = json as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return .bool(num.boolValue)
            }
            let d = num.doubleValue
            return .number(d.isFinite ? (d == 0 ? 0 : d) : 0)
        }
        if let b = json as? Bool { return .bool(b) }
        if let s = json as? String { return .string(s) }
        if let arr = json as? [Any] { return .array(arr.map { from(json: $0) }) }
        if let dict = json as? [String: Any] {
            var out: [String: CirValue] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict {
                out[k] = from(json: v)
            }
            return .object(out)
        }
        if let nsDict = json as? NSDictionary {
            var out: [String: CirValue] = [:]
            out.reserveCapacity(nsDict.count)
            for (k, v) in nsDict {
                if let ks = k as? String {
                    out[ks] = from(json: v)
                }
            }
            return .object(out)
        }
        return .null
    }

    func toJSON() -> Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .number(let n): return n.isFinite ? n : 0
        case .string(let s): return s
        case .array(let xs): return xs.map { $0.toJSON() }
        case .object(let dict):
            var out: [String: Any] = [:]
            out.reserveCapacity(dict.count)
            for (k, v) in dict { out[k] = v.toJSON() }
            return out
        }
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var numberValue: Double? {
        if case .number(let n) = self { return n }
        return nil
    }

    var boolValue: Bool? {
        if case .bool(let b) = self { return b }
        return nil
    }

    var arrayValue: [CirValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    var objectValue: [String: CirValue]? {
        if case .object(let o) = self { return o }
        return nil
    }

    var isNull: Bool {
        if case .null = self { return true }
        return false
    }
}

typealias CirState = [String: CirValue]

struct CirStateSlot: Equatable, Sendable {
    let type: CirSlotType
    let initValue: CirValue?
    let persist: Bool
}

enum CirExprRef: Equatable, Sendable {
    case index(Int)
    case inline(CirValue)

    static func parse(_ raw: CirValue) -> CirExprRef {
        if case .number(let n) = raw, let idx = CirSafeInt.exact(n) {
            return .index(idx)
        }
        return .inline(raw)
    }
}

struct CirEach: Equatable, Sendable {
    let listExpr: CirExprRef
    let templateNode: Int
}

enum CirNodeKind: String, Equatable, Sendable, CaseIterable {
    case surface = "Surface"
    case inset = "Inset"
    case stack = "Stack"
    case row = "Row"
    case grid = "Grid"
    case divider = "Divider"
    case match = "Match"
    case text = "Text"
    case metric = "Metric"
    case badge = "Badge"
    case progress = "Progress"
    case gauge = "Gauge"
    case kv = "Kv"
    case table = "Table"
    case list = "List"
    case item = "Item"
    case chart = "Chart"
    case rangeBar = "RangeBar"
    case clock = "Clock"
    case svg = "Svg"
    case media = "Media"
    case linkCard = "LinkCard"
    case diff = "Diff"
    case tabs = "Tabs"
    case tab = "Tab"
    case collapse = "Collapse"
    case slider = "Slider"
    case stepper = "Stepper"
    case segmented = "Segmented"
    case toggle = "Toggle"
    case input = "Input"
    case button = "Button"
}

struct CirNode: Equatable, Sendable {
    let type: CirNodeKind
    let when: CirExprRef?
    let children: [Int]
    let each: CirEach?
    let props: [String: CirValue]
    let onPress: Int?
    let onChange: Int?
    let cases: [String: [Int]]
}

struct CirPayload: Equatable, Sendable {
    let version: Int
    let format: String
    let summary: String
    let title: String?
    let icon: String?
    let source: String?
    let observedAt: String?
    let streaming: Bool
    let clock: CirClock
    let consts: [CirValue]
    let data: [String: CirValue]
    let state: [String: CirStateSlot]
    let exprs: [CirValue]
    let handlers: [[CirValue]]
    let nodes: [CirNode]
    let root: Int

    init(
        version: Int,
        format: String,
        summary: String,
        title: String?,
        icon: String?,
        source: String?,
        observedAt: String?,
        streaming: Bool,
        clock: CirClock,
        consts: [CirValue],
        data: [String: CirValue],
        state: [String: CirStateSlot],
        exprs: [CirValue],
        handlers: [[CirValue]],
        nodes: [CirNode],
        root: Int
    ) {
        self.version = version
        self.format = format
        self.summary = summary
        self.title = title
        self.icon = icon
        self.source = source
        self.observedAt = observedAt
        self.streaming = streaming
        self.clock = clock
        self.consts = consts
        self.data = data
        self.state = state
        self.exprs = exprs
        self.handlers = handlers
        self.nodes = nodes
        self.root = root
    }

    private static func detectExplicitMedium(nodes: [CirNode], exprs: [CirValue]) -> Bool {
        for node in nodes {
            if node.cases["medium"] != nil { return true }
            if let when = node.when, case .inline(let v) = when, exprMentionsMediumSize(v, depth: 0) {
                return true
            }
        }
        for e in exprs {
            if exprMentionsMediumSize(e, depth: 0) { return true }
        }
        return false
    }

    private static func exprMentionsMediumSize(_ expr: CirValue, depth: Int) -> Bool {
        guard depth <= CirLimits.maxExprDepth, case .array(let arr) = expr, arr.count >= 2 else { return false }
        if (arr[0] == .string("eq") || arr[0] == .string("neq")), arr.count >= 3 {
            let isEnvSize1 = (arr[1].arrayValue?.count ?? 0) >= 2 && arr[1].arrayValue?[0] == .string("env") && arr[1].arrayValue?[1] == .string("size")
            let isEnvSize2 = (arr[2].arrayValue?.count ?? 0) >= 2 && arr[2].arrayValue?[0] == .string("env") && arr[2].arrayValue?[1] == .string("size")
            if (isEnvSize1 && arr[2] == .string("medium")) || (isEnvSize2 && arr[1] == .string("medium")) {
                return true
            }
        }
        for i in 1..<arr.count {
            if exprMentionsMediumSize(arr[i], depth: depth + 1) { return true }
        }
        return false
    }
}

// MARK: - Security & Static Validation (aligned with cir.ts & files.ts)

enum CirSecurity {
    static let forbiddenKeys: Set<String> = ["__proto__", "constructor", "prototype"]

    static let semanticPaints: Set<String> = [
        "none", "neutral", "muted", "brand", "info", "success", "warning", "error",
        "fg", "fg-primary", "fg-secondary", "fg-muted", "fg-tertiary",
        "bg", "bg-primary", "bg-secondary", "accent",
    ]

    private static let stateKeyRegex = try! NSRegularExpression(pattern: #"^[a-zA-Z_][a-zA-Z0-9_.]{0,63}$"#)
    private static let hexColorRegex = try! NSRegularExpression(pattern: #"^#(?:[0-9a-fA-F]{6}|[0-9a-fA-F]{8})$"#)
    private static let svgPathRegex = try! NSRegularExpression(pattern: #"^[MmLlHhVvCcSsQqTtAaZz0-9eE+\-.,\s]{1,4000}$"#)
    private static let svgPointsRegex = try! NSRegularExpression(pattern: #"^[0-9eE+\-.,\s]{1,4000}$"#)
    private static let svgDasharrayRegex = try! NSRegularExpression(pattern: #"^[0-9.,\s]{1,64}$"#)
    private static let signedCasMediaPathRegex = try! NSRegularExpression(
        pattern: #"^/v1/comma/cas/ui/[a-zA-Z0-9._\-/]{1,1007}$"#
    )

    private static func matches(_ regex: NSRegularExpression, _ s: String) -> Bool {
        let range = NSRange(s.startIndex..., in: s)
        return regex.firstMatch(in: s, range: range) != nil
    }

    static func isForbiddenKey(_ key: String) -> Bool {
        forbiddenKeys.contains(key)
    }

    static func isValidStateKey(_ key: String) -> Bool {
        !forbiddenKeys.contains(key) && matches(stateKeyRegex, key)
    }

    static func isSafePaint(_ paint: String) -> Bool {
        guard !paint.isEmpty, paint.count <= 32 else { return false }
        let lower = paint.lowercased()
        if lower.contains("url(") || lower.contains("script") || lower.contains("expression") {
            return false
        }
        return semanticPaints.contains(paint) || matches(hexColorRegex, paint)
    }

    /// Strictly validates a public `https://` URL:
    /// - Rejects non-https, userinfo, control characters, backslash, whitespace
    /// - Rejects `localhost`, `*.localhost`, `*.local`, `*.internal`, single-label hosts
    /// - Rejects IPv4 loopback/private/link-local/CGNAT/multicast and IPv6 loopback/ULA/link-local/mapped-private
    static func isSafeHttpsUrl(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= 4000, raw.hasPrefix("https://") else { return false }
        for scalar in raw.unicodeScalars {
            if scalar.value <= 0x20 || scalar.value == 0x7F || scalar.value == 0x5C {
                return false
            }
        }
        guard let comps = URLComponents(string: raw),
              comps.scheme?.lowercased() == "https",
              let rawHost = comps.host, !rawHost.isEmpty,
              comps.user == nil, comps.password == nil else {
            return false
        }
        let host = rawHost.lowercased()
        if host.hasSuffix(".") { return false }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") || host.hasSuffix(".internal") {
            return false
        }
        // IPv6 literal (binary inet_pton check; rejects zone IDs, loopback, ULA, link-local, multicast, IPv4-mapped/compat/NAT64 private)
        let unwrappedV6 = (host.hasPrefix("[") && host.hasSuffix("]")) ? String(host.dropFirst().dropLast()) : host
        if unwrappedV6.contains(":") || host.hasPrefix("[") || host.hasSuffix("]") {
            return isPublicIpv6(unwrappedV6)
        }
        // Strict 4-octet decimal IPv4 (no leading zeros)
        if let octets = parseStrictDecimalIpv4(host) {
            return !isPrivateIpv4Octets(octets.0, octets.1, octets.2, octets.3)
        }
        // Public ASCII domain name: >=2 labels, [a-z0-9-] (no leading/trailing hyphen), TLD strictly [a-z]{2,}
        return isPublicDomainName(host)
    }

    private static func parseStrictDecimalIpv4(_ host: String) -> (UInt8, UInt8, UInt8, UInt8)? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, part.count <= 3 else { return nil }
            if part.count > 1, part.first == "0" { return nil }
            guard part.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }),
                  let val = Int(part), val >= 0, val <= 255 else { return nil }
            octets.append(UInt8(val))
        }
        return (octets[0], octets[1], octets[2], octets[3])
    }

    private static func isPrivateIpv4Octets(_ a: UInt8, _ b: UInt8, _ c: UInt8, _ d: UInt8) -> Bool {
        _ = c; _ = d
        return a == 0
            || a == 10
            || (a == 100 && (64...127).contains(b))
            || a == 127
            || (a == 169 && b == 254)
            || (a == 172 && (16...31).contains(b))
            || (a == 192 && b == 168)
            || a >= 224
    }

    private static func isPublicIpv6(_ addr: String) -> Bool {
        guard !addr.isEmpty, !addr.contains("%") else { return false }
        var in6 = in6_addr()
        guard addr.withCString({ inet_pton(AF_INET6, $0, &in6) }) == 1 else { return false }
        let b: [UInt8] = withUnsafeBytes(of: &in6) { Array($0) }
        guard b.count == 16 else { return false }
        // :: (unspecified) and ::1 (loopback)
        let prefix15Zero = b[0..<15].allSatisfy { $0 == 0 }
        if prefix15Zero && (b[15] == 0 || b[15] == 1) { return false }
        // fe80::/10 (link-local), fc00::/7 (ULA), ff00::/8 (multicast)
        if b[0] == 0xfe && (b[1] & 0xc0) == 0x80 { return false }
        if (b[0] & 0xfe) == 0xfc { return false }
        if b[0] == 0xff { return false }
        // IPv4-mapped ::ffff:0:0/96
        if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 0xff && b[11] == 0xff {
            return !isPrivateIpv4Octets(b[12], b[13], b[14], b[15])
        }
        // IPv4-compatible ::/96
        if b[0..<12].allSatisfy({ $0 == 0 }) {
            return !isPrivateIpv4Octets(b[12], b[13], b[14], b[15])
        }
        // NAT64 well-known prefix 64:ff9b::/96
        if b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xff && b[3] == 0x9b && b[4..<12].allSatisfy({ $0 == 0 }) {
            return !isPrivateIpv4Octets(b[12], b[13], b[14], b[15])
        }
        return true
    }

    private static func isPublicDomainName(_ host: String) -> Bool {
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        for label in labels {
            guard !label.isEmpty, label.count <= 63 else { return false }
            if label.first == "-" || label.last == "-" { return false }
            for s in label.unicodeScalars {
                let v = s.value
                let ok = (v >= 97 && v <= 122) || (v >= 48 && v <= 57) || v == 45
                if !ok { return false }
            }
        }
        guard let tld = labels.last, tld.count >= 2 else { return false }
        return tld.unicodeScalars.allSatisfy { $0.value >= 97 && $0.value <= 122 }
    }

    /// Strict media source allowlist matching `clients/packages/core/src/files.ts`:
    /// ONLY signed CAS UI paths (`/v1/comma/cas/ui/...`, 18...1024 chars, no traversal/query/fragment/backslash/percent)
    /// or validated public `https://` URLs.
    static func isSignedCasUiMediaPath(_ src: String) -> Bool {
        guard src.count >= 18, src.count <= 1024, src.hasPrefix("/v1/comma/cas/ui/") else { return false }
        if src.contains("..") || src.contains("?") || src.contains("#") || src.contains("\\") || src.contains("%") {
            return false
        }
        for scalar in src.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { return false }
        }
        return matches(signedCasMediaPathRegex, src)
    }

    static func isSafeMediaSrc(_ src: String) -> Bool {
        guard !src.isEmpty, src.count <= 2048 else { return false }
        if src.hasPrefix("https://") {
            return isSafeHttpsUrl(src)
        }
        return isSignedCasUiMediaPath(src)
    }

    /// Linear, zero-backtracking SVG transform parser & validator (max 128 chars, up to 4 ops).
    /// Supports `translate(x[,y])`, `scale(x[,y])`, `rotate(deg[,cx,cy])`.
    static func parseSvgTransforms(_ raw: String) -> [(fn: String, args: [Double])]? {
        guard !raw.isEmpty, raw.count <= CirLimits.maxSvgTransformLength else { return nil }
        var ops: [(fn: String, args: [Double])] = []
        var idx = raw.startIndex
        let end = raw.endIndex

        func skipSpaces() {
            while idx < end, raw[idx].isWhitespace { idx = raw.index(after: idx) }
        }

        skipSpaces()
        while idx < end {
            guard ops.count < 4 else { return nil }
            let nameStart = idx
            while idx < end, raw[idx].isLetter { idx = raw.index(after: idx) }
            let fn = String(raw[nameStart..<idx])
            guard fn == "translate" || fn == "scale" || fn == "rotate" else { return nil }
            guard idx < end, raw[idx] == "(" else { return nil }
            idx = raw.index(after: idx)
            guard let closeIdx = raw[idx..<end].firstIndex(of: ")") else { return nil }
            let argSlice = raw[idx..<closeIdx]
            let tokens = argSlice.split(whereSeparator: { $0.isWhitespace || $0 == "," })
            guard (1...3).contains(tokens.count) else { return nil }
            var nums: [Double] = []
            nums.reserveCapacity(tokens.count)
            for tok in tokens {
                guard let d = Double(tok), d.isFinite else { return nil }
                nums.append(d)
            }
            if (fn == "translate" || fn == "scale"), nums.count > 2 { return nil }
            ops.append((fn, nums))
            idx = raw.index(after: closeIdx)
            skipSpaces()
        }
        return ops.isEmpty ? nil : ops
    }

    static func parseViewBox(_ raw: String) -> (x: Double, y: Double, width: Double, height: Double)? {
        let parts = raw.split(whereSeparator: { $0.isWhitespace || $0 == "," }).compactMap { Double($0) }
        guard parts.count == 4, parts.allSatisfy(\.isFinite), parts[2] > 0, parts[3] > 0 else { return nil }
        return (parts[0], parts[1], parts[2], parts[3])
    }

    static func isStateWithinBudget(_ state: CirState) -> Bool {
        guard state.count <= CirLimits.maxStateKeys else { return false }
        let jsonObj = CirValue.object(state).toJSON()
        guard JSONSerialization.isValidJSONObject(jsonObj),
              let data = try? JSONSerialization.data(withJSONObject: jsonObj) else {
            return false
        }
        return data.count <= CirLimits.maxStateBytes
    }

    static func isSafeSvgShape(_ shape: CirValue, count: inout Int, depth: Int = 0) -> Bool {
        guard depth <= 6, let obj = shape.objectValue else { return false }
        count += 1
        if count > CirLimits.maxSvgShapes { return false }
        guard let type = obj["type"]?.stringValue else { return false }
        let lowerType = type.lowercased()
        if lowerType == "foreignobject" || lowerType == "script" || lowerType == "image" || lowerType == "use" {
            return false
        }
        for key in ["fill", "stroke", "darkFill", "darkStroke"] {
            if let v = obj[key], !v.isNull {
                guard let s = v.stringValue, isSafePaint(s) else { return false }
            }
        }
        if let fr = obj["fillRule"], !fr.isNull {
            guard let s = fr.stringValue, s == "nonzero" || s == "evenodd" else { return false }
        }
        if let sw = obj["strokeWidth"], !sw.isNull {
            guard let n = sw.numberValue, n.isFinite, n >= 0, n <= 64 else { return false }
        }
        if let lc = obj["strokeLinecap"], !lc.isNull {
            guard let s = lc.stringValue, s == "butt" || s == "round" || s == "square" else { return false }
        }
        if let lj = obj["strokeLinejoin"], !lj.isNull {
            guard let s = lj.stringValue, s == "miter" || s == "round" || s == "bevel" else { return false }
        }
        if let da = obj["strokeDasharray"], !da.isNull {
            guard let s = da.stringValue, matches(svgDasharrayRegex, s) else { return false }
        }
        if let op = obj["opacity"], !op.isNull {
            guard let n = op.numberValue, n.isFinite, n >= 0, n <= 1 else { return false }
        }
        func hasFiniteNums(_ keys: [String]) -> Bool {
            keys.allSatisfy { k in
                guard let n = obj[k]?.numberValue else { return false }
                return n.isFinite
            }
        }
        switch type {
        case "G":
            if let tf = obj["transform"], !tf.isNull {
                guard let s = tf.stringValue, parseSvgTransforms(s) != nil else { return false }
            }
            guard let children = obj["children"]?.arrayValue else { return false }
            return children.allSatisfy { isSafeSvgShape($0, count: &count, depth: depth + 1) }
        case "Path":
            guard let d = obj["d"]?.stringValue else { return false }
            return matches(svgPathRegex, d)
        case "Circle":
            return hasFiniteNums(["cx", "cy", "r"]) && (obj["r"]?.numberValue ?? -1) >= 0
        case "Rect":
            guard hasFiniteNums(["x", "y", "width", "height"]),
                  (obj["width"]?.numberValue ?? -1) >= 0,
                  (obj["height"]?.numberValue ?? -1) >= 0 else { return false }
            if let rx = obj["rx"], !rx.isNull, rx.numberValue?.isFinite != true { return false }
            if let ry = obj["ry"], !ry.isNull, ry.numberValue?.isFinite != true { return false }
            return true
        case "Line":
            return hasFiniteNums(["x1", "y1", "x2", "y2"])
        case "Polyline", "Polygon":
            guard let pts = obj["points"]?.stringValue else { return false }
            return matches(svgPointsRegex, pts)
        case "Text":
            guard hasFiniteNums(["x", "y"]), let text = obj["text"]?.stringValue, text.count <= 200 else { return false }
            return true
        default:
            return false
        }
    }
}

enum CirValidationResult: Equatable, Sendable {
    case valid(nodeCount: Int)
    case invalid(reason: String)

    var isValid: Bool {
        if case .valid = self { return true }
        return false
    }
}

enum CirValidator {
    static func decodeAndValidate(raw: Any?) -> Result<CirPayload, CirValidationError> {
        let val = CirValue.from(json: raw)
        return decodeAndValidate(value: val)
    }

    static func decodeAndValidate(value: CirValue) -> Result<CirPayload, CirValidationError> {
        guard let obj = value.objectValue else {
            return .failure(.invalid("Invalid CIR v1 payload header"))
        }
        guard obj["format"]?.stringValue == CirLimits.format,
              let ver = obj["version"]?.numberValue, ver == Double(CirLimits.version),
              let rawNodes = obj["nodes"]?.arrayValue,
              let rawRoot = obj["root"]?.numberValue else {
            return .failure(.invalid("Invalid CIR v1 payload header"))
        }
        guard let summary = obj["summary"]?.stringValue else {
            return .failure(.invalid("CIR payload missing summary"))
        }
        let clock: CirClock
        if let rawClock = obj["clock"], !rawClock.isNull {
            guard let s = rawClock.stringValue, let c = CirClock(rawValue: s) else {
                return .failure(.invalid("Invalid CIR clock mode"))
            }
            clock = c
        } else {
            clock = .none
        }
        guard let consts = obj["consts"]?.arrayValue, consts.count <= CirLimits.maxConsts else {
            return .failure(.invalid("CIR consts table invalid or exceeds budget"))
        }
        guard let exprs = obj["exprs"]?.arrayValue, exprs.count <= CirLimits.maxExprs else {
            return .failure(.invalid("CIR exprs table invalid or exceeds budget"))
        }
        guard let rawHandlers = obj["handlers"]?.arrayValue, rawHandlers.count <= CirLimits.maxHandlers else {
            return .failure(.invalid("CIR handlers table invalid or exceeds budget"))
        }
        guard !rawNodes.isEmpty, rawNodes.count <= CirLimits.maxNodes else {
            return .failure(.invalid("CIR nodes table empty or exceeds budget"))
        }
        guard let root = CirSafeInt.exactIndex(rawRoot, upperBound: rawNodes.count) else {
            return .failure(.invalid("CIR root index out of bounds"))
        }
        guard let data = obj["data"]?.objectValue else {
            return .failure(.invalid("CIR data must be an object"))
        }
        guard let rawState = obj["state"]?.objectValue else {
            return .failure(.invalid("CIR state must be an object"))
        }
        if rawState.count > CirLimits.maxStateKeys {
            return .failure(.invalid("CIR state exceeds key budget"))
        }

        if let stateBytes = serializedByteCount(CirValue.object(rawState)), stateBytes > CirLimits.maxStateBytes {
            return .failure(.invalid("CIR state exceeds 32 KiB byte budget"))
        }
        let constBytes = serializedByteCount(CirValue.array(consts)) ?? (CirLimits.maxConstsDataBytes + 1)
        let dataBytes = serializedByteCount(CirValue.object(data)) ?? (CirLimits.maxConstsDataBytes + 1)
        if constBytes + dataBytes > CirLimits.maxConstsDataBytes {
            return .failure(.invalid("CIR consts/data exceeds byte budget"))
        }

        var stateSlots: [String: CirStateSlot] = [:]
        stateSlots.reserveCapacity(rawState.count)
        for (k, v) in rawState {
            guard CirSecurity.isValidStateKey(k) else {
                return .failure(.invalid("Invalid CIR state key: \(k)"))
            }
            if let slotObj = v.objectValue {
                let slotType = slotObj["type"]?.stringValue.flatMap(CirSlotType.init(rawValue:)) ?? .any
                let initVal = slotObj["init"]
                let persist = slotObj["persist"]?.boolValue ?? true
                stateSlots[k] = CirStateSlot(type: slotType, initValue: initVal, persist: persist)
            } else {
                stateSlots[k] = CirStateSlot(type: .any, initValue: v, persist: true)
            }
        }

        for i in 0..<exprs.count {
            if let err = checkExprAcyclic(exprs[i], currentIdx: i, exprCount: exprs.count, depth: 0) {
                return .failure(.invalid(err))
            }
        }

        var handlers: [[CirValue]] = []
        handlers.reserveCapacity(rawHandlers.count)
        for rawH in rawHandlers {
            guard let ops = rawH.arrayValue, ops.count <= CirLimits.maxHandlerOps else {
                return .failure(.invalid("CIR handler invalid or exceeds op budget"))
            }
            for op in ops {
                guard let opArr = op.arrayValue, let name = opArr.first?.stringValue else {
                    return .failure(.invalid("CIR handler op invalid"))
                }
                if name == "set" || name == "toggle" || name == "inc" {
                    guard opArr.count >= 2, let key = opArr[1].stringValue, CirSecurity.isValidStateKey(key) else {
                        return .failure(.invalid("CIR handler targets invalid state key"))
                    }
                }
                let exprStart = (name == "set" || name == "inc") ? 2 : 1
                if exprStart < opArr.count {
                    for ai in exprStart..<opArr.count {
                        let arg = opArr[ai]
                        if case .number(let n) = arg {
                            guard CirSafeInt.exactIndex(n, upperBound: exprs.count) != nil else {
                                return .failure(.invalid("CIR handler expr ref out of bounds"))
                            }
                        } else if case .array = arg {
                            if let err = checkExprAcyclic(arg, currentIdx: -1, exprCount: exprs.count, depth: 0) {
                                return .failure(.invalid(err))
                            }
                        }
                    }
                }
            }
            handlers.append(ops)
        }

        var nodes: [CirNode] = []
        nodes.reserveCapacity(rawNodes.count)
        for rawNode in rawNodes {
            guard let nObj = rawNode.objectValue,
                  let typeStr = nObj["type"]?.stringValue,
                  let kind = CirNodeKind(rawValue: typeStr) else {
                return .failure(.invalid("CIR invalid node type"))
            }
            let whenRef: CirExprRef? = nObj["when"].flatMap { $0.isNull ? nil : CirExprRef.parse($0) }
            let children: [Int] = (nObj["children"]?.arrayValue ?? []).map { v in
                guard case .number(let n) = v, let idx = CirSafeInt.exact(n) else { return -1 }
                return idx
            }
            var each: CirEach?
            if let rawEach = nObj["each"]?.objectValue {
                guard let listExprRaw = rawEach["listExpr"],
                      let tmplNum = rawEach["templateNode"]?.numberValue,
                      let tmplIdx = CirSafeInt.exact(tmplNum) else {
                    return .failure(.invalid("CIR invalid each specification"))
                }
                each = CirEach(listExpr: CirExprRef.parse(listExprRaw), templateNode: tmplIdx)
            }
            let props = nObj["props"]?.objectValue ?? [:]
            let onPress: Int? = nObj["onPress"]?.numberValue.flatMap(CirSafeInt.exact)
            let onChange: Int? = nObj["onChange"]?.numberValue.flatMap(CirSafeInt.exact)
            var cases: [String: [Int]] = [:]
            if let rawCases = nObj["cases"]?.objectValue {
                for (ck, cv) in rawCases {
                    if case .number(let n) = cv, let idx = CirSafeInt.exact(n) {
                        cases[ck] = [idx]
                    } else if case .array(let arr) = cv {
                        cases[ck] = arr.map { v in
                            if case .number(let n) = v, let idx = CirSafeInt.exact(n) { return idx }
                            return -1
                        }
                    }
                }
            }
            if kind == .diff,
               (props["beforeNode"] != nil || props["afterNode"] != nil || nObj["beforeNode"] != nil || nObj["afterNode"] != nil) {
                return .failure(.invalid("CIR Diff must use children [before, after] instead of beforeNode/afterNode"))
            }
            nodes.append(CirNode(
                type: kind,
                when: whenRef,
                children: children,
                each: each,
                props: props,
                onPress: onPress,
                onChange: onChange,
                cases: cases
            ))
        }

        let payload = CirPayload(
            version: CirLimits.version,
            format: CirLimits.format,
            summary: summary,
            title: obj["title"]?.stringValue,
            icon: obj["icon"]?.stringValue,
            source: obj["source"]?.stringValue,
            observedAt: obj["observedAt"]?.stringValue,
            streaming: obj["streaming"]?.boolValue ?? false,
            clock: clock,
            consts: consts,
            data: data,
            state: stateSlots,
            exprs: exprs,
            handlers: handlers,
            nodes: nodes,
            root: root
        )

        switch validateTree(payload) {
        case .valid:
            return .success(payload)
        case .invalid(let reason):
            return .failure(.invalid(reason))
        }
    }

    static func validateTree(_ payload: CirPayload) -> CirValidationResult {
        var visitedCount = 0
        var inStack = Set<Int>()

        func checkRef(_ ref: CirExprRef) -> String? {
            switch ref {
            case .index(let idx):
                if idx < 0 || idx >= payload.exprs.count { return "CIR expr ref out of bounds" }
                return nil
            case .inline(let v):
                return checkExprAcyclic(v, currentIdx: -1, exprCount: payload.exprs.count, depth: 0)
            }
        }

        func checkPropExprs(_ val: CirValue, depth: Int) -> String? {
            if depth > 8 { return "CIR prop nesting exceeds depth budget" }
            switch val {
            case .array(let xs):
                for el in xs {
                    if let err = checkPropExprs(el, depth: depth + 1) { return err }
                }
                return nil
            case .object(let dict):
                if let exprRaw = dict["$expr"] {
                    return checkRef(CirExprRef.parse(exprRaw))
                }
                for v in dict.values {
                    if let err = checkPropExprs(v, depth: depth + 1) { return err }
                }
                return nil
            default:
                return nil
            }
        }

        func walk(_ idx: Int, depth: Int, inEach: Bool) -> String? {
            if depth > CirLimits.maxDepth { return "CIR tree exceeds depth budget" }
            guard idx >= 0, idx < payload.nodes.count else { return "CIR node index out of bounds" }
            if inStack.contains(idx) { return "CIR node graph contains a cycle" }
            visitedCount += 1
            if visitedCount > CirLimits.maxNodes { return "CIR tree exceeds node budget" }

            let node = payload.nodes[idx]
            if let when = node.when, let err = checkRef(when) { return err }
            if let bind = node.props["bind"], !bind.isNull {
                guard let key = bind.stringValue, CirSecurity.isValidStateKey(key) else {
                    return "CIR node bind targets invalid state key"
                }
            }
            if let err = checkPropExprs(.object(node.props), depth: 0) { return err }

            if node.type == .media, let srcVal = node.props["src"], !srcVal.isNull {
                guard let src = srcVal.stringValue, CirSecurity.isSafeMediaSrc(src) else {
                    return "CIR Media.src must be a static safe media URL or signed CAS UI path"
                }
            }
            if let people = node.props["people"]?.arrayValue {
                for person in people {
                    if let srcVal = person.objectValue?["src"], !srcVal.isNull {
                        guard let src = srcVal.stringValue, CirSecurity.isSafeMediaSrc(src) else {
                            return "CIR people[].src must be a static safe media URL or signed CAS UI path"
                        }
                    }
                }
            }
            if node.type == .linkCard {
                if let fav = node.props["favicon"], !fav.isNull {
                    guard let s = fav.stringValue, CirSecurity.isSafeHttpsUrl(s) else {
                        return "CIR LinkCard.favicon must be a static safe https URL"
                    }
                }
                if let og = node.props["ogImage"], !og.isNull {
                    guard let s = og.stringValue, CirSecurity.isSafeHttpsUrl(s) else {
                        return "CIR LinkCard.ogImage must be a static safe https URL"
                    }
                }
            }
            if node.type == .svg {
                if let vb = node.props["viewBox"], !vb.isNull {
                    guard let s = vb.stringValue, CirSecurity.parseViewBox(s) != nil else {
                        return "CIR Svg invalid viewBox"
                    }
                }
                if let shapes = node.props["shapes"]?.arrayValue {
                    var svgCount = 0
                    for sh in shapes {
                        if !CirSecurity.isSafeSvgShape(sh, count: &svgCount, depth: 0) {
                            return "CIR Svg contains unsafe shape or exceeds 64 shapes"
                        }
                    }
                }
            }

            inStack.insert(idx)
            defer { inStack.remove(idx) }

            for childIdx in node.children {
                if let err = walk(childIdx, depth: depth + 1, inEach: inEach) { return err }
            }
            if let each = node.each {
                if inEach { return "CIR nested each is forbidden" }
                if let err = checkRef(each.listExpr) { return err }
                if let err = walk(each.templateNode, depth: depth + 1, inEach: true) { return err }
            }
            for targets in node.cases.values {
                for t in targets {
                    if let err = walk(t, depth: depth + 1, inEach: inEach) { return err }
                }
            }
            return nil
        }

        if let err = walk(payload.root, depth: 0, inEach: false) {
            return .invalid(reason: err)
        }
        return .valid(nodeCount: visitedCount)
    }

    private static func checkExprAcyclic(_ expr: CirValue, currentIdx: Int, exprCount: Int, depth: Int) -> String? {
        if depth > CirLimits.maxExprDepth { return "CIR expression exceeds depth budget" }
        guard case .array(let arr) = expr else { return nil }
        guard let op = arr.first?.stringValue else { return "CIR expression op must be a string" }
        if op == "ref" {
            guard arr.count >= 2, case .number(let n) = arr[1],
                  let target = CirSafeInt.exactIndex(n, upperBound: exprCount) else {
                return "CIR ref index out of bounds"
            }
            if currentIdx >= 0 && target >= currentIdx { return "CIR cyclic or forward expression reference" }
            return nil
        }
        if op == "state" || op == "hasState" || op == "data" {
            for i in 1..<arr.count {
                if case .string(let s) = arr[i], CirSecurity.isForbiddenKey(s) {
                    return "CIR forbidden key access"
                }
            }
        }
        for i in 1..<arr.count {
            let arg = arr[i]
            if case .array = arg {
                if let err = checkExprAcyclic(arg, currentIdx: currentIdx, exprCount: exprCount, depth: depth + 1) {
                    return err
                }
            } else if (op == "filter" || op == "map" || op == "sortBy"), i == 2, case .number(let n) = arg {
                guard let target = CirSafeInt.exactIndex(n, upperBound: exprCount),
                      (currentIdx < 0 || target < currentIdx) else {
                    return "CIR collection callback expr ref invalid or cyclic"
                }
            }
        }
        return nil
    }

    private static func serializedByteCount(_ value: CirValue) -> Int? {
        let obj = value.toJSON()
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj) else {
            return nil
        }
        return data.count
    }
}

enum CirValidationError: Error, Equatable, Sendable {
    case invalid(String)

    var reason: String {
        switch self {
        case .invalid(let msg): return msg
        }
    }
}
