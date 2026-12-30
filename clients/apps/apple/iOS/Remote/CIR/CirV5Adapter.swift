import Foundation

// MARK: - Unified CIR Payload Decoder & Lossless Legacy v4/v5 -> CIR v1 Adapter

enum CirPayloadDecoder {
    /// Decodes a raw `dynamicUi` payload JSON (either native `CIR v1` version 6 or legacy declarative v4/v5 `payload.view`)
    /// into a validated `CirPayload`. Returns `nil` for script-only v1–v3 HTML widgets or invalid payloads.
    static func decode(raw: Any?) -> CirPayload? {
        let val = CirValue.from(json: raw)
        guard let obj = val.objectValue else { return nil }
        if obj["format"]?.stringValue == CirLimits.format,
           obj["version"]?.numberValue == Double(CirLimits.version) {
            if case .success(let payload) = CirValidator.decodeAndValidate(value: val) {
                return payload
            }
            return nil
        }
        if obj["view"]?.objectValue?["type"]?.stringValue != nil {
            return CirV5Adapter.convert(value: val)
        }
        return nil
    }
}

/// Pure lossless adapter converting legacy v4/v5 `DeclarativeUiPayload` (`payload.view`) into a validated `CirPayload`.
/// Byte-level contract parity with `clients/packages/chat-contract/src/dynamic-ui/v5ToCir.ts`:
/// - Discriminated & undiscriminated actions (`{set/toggle/inc/request/openUrl/expand}` + `{$state}`)
/// - Bounded arithmetic template parser (`{days * rate}`, `round`/`floor`/`ceil`/`abs`/`min`/`max`)
/// - `{{`/`}}` literal brace escapes, `compileNumeric` for Progress/Gauge
/// - `tabs.items[].body`, `collapse.body`, `link -> LinkCard`, `list.items[]`
/// - `collectV5StateKeys` recursive state slot discovery with `.any` slot type so Toggle/scalar type changes persist
/// - SVG default `stroke: "neutral"`, `dash: true -> "4 3"`, 64-shape cap
enum CirV5Adapter {
    private final class Builder {
        var consts: [CirValue] = []
        var exprs: [CirValue] = []
        var handlers: [[CirValue]] = []
        var nodes: [CirNode] = []
        let stateKeys: [String]

        init(stateKeys: [String]) {
            self.stateKeys = stateKeys
        }

        func addConst(_ v: CirValue) -> Int {
            consts.append(v)
            return consts.count - 1
        }

        func addExpr(_ e: CirValue) -> Int {
            exprs.append(e)
            return exprs.count - 1
        }

        func addHandler(_ ops: [CirValue]) -> Int {
            handlers.append(ops)
            return handlers.count - 1
        }

        func addNode(_ n: CirNode) -> Int {
            nodes.append(n)
            return nodes.count - 1
        }
    }

    static func convert(value: CirValue) -> CirPayload? {
        guard let obj = value.objectValue,
              let view = obj["view"]?.objectValue,
              view["type"]?.stringValue != nil else { return nil }

        var stateSlots: [String: CirStateSlot] = [:]
        var orderedKeys: [String] = []
        var seenKeys = Set<String>()

        if let rawState = obj["state"]?.objectValue {
            for (k, v) in rawState.sorted(by: { $0.key < $1.key }) {
                guard let safeKey = v5SafeKey(k) else { continue }
                if seenKeys.insert(safeKey).inserted { orderedKeys.append(safeKey) }
                // v5 permits scalar type changes (e.g. 0 -> true); keep slot `.any` so save+restore preserves updates.
                stateSlots[safeKey] = CirStateSlot(type: .any, initValue: v, persist: true)
            }
        }

        var discovered = Set<String>()
        collectV5StateKeys(view, out: &discovered)
        for sk in discovered.sorted() {
            if seenKeys.insert(sk).inserted { orderedKeys.append(sk) }
            if stateSlots[sk] == nil {
                stateSlots[sk] = CirStateSlot(type: .any, initValue: nil, persist: true)
            }
        }

        let b = Builder(stateKeys: orderedKeys)
        guard let rootIdx = compileNode(view, builder: b, depth: 0) else { return nil }

        let summary = obj["summary"]?.stringValue ?? ""
        let payload = CirPayload(
            version: CirLimits.version,
            format: CirLimits.format,
            summary: summary,
            title: obj["title"]?.stringValue ?? view["title"]?.stringValue,
            icon: obj["icon"]?.stringValue ?? view["icon"]?.stringValue,
            source: obj["source"]?.stringValue ?? view["source"]?.stringValue,
            observedAt: obj["observedAt"]?.stringValue ?? view["observedAt"]?.stringValue,
            streaming: obj["streaming"]?.boolValue ?? false,
            clock: .none,
            consts: b.consts,
            data: obj["data"]?.objectValue ?? [:],
            state: stateSlots,
            exprs: b.exprs,
            handlers: b.handlers,
            nodes: b.nodes,
            root: rootIdx
        )

        guard CirValidator.validateTree(payload).isValid else { return nil }
        return payload
    }

    private static func v5SafeKey(_ key: String) -> String? {
        guard !key.isEmpty, key.count <= 64 else { return nil }
        if CirSecurity.isForbiddenKey(key) {
            let safe = "v5_safe_\(key)"
            return CirSecurity.isValidStateKey(safe) ? safe : nil
        }
        return CirSecurity.isValidStateKey(key) ? key : nil
    }

    // MARK: - Recursive State Key Discovery

    private static func collectActionKeys(_ action: [String: CirValue], out: inout Set<String>) {
        if let setObj = action["set"]?.objectValue {
            for k in setObj.keys {
                if let sk = v5SafeKey(k) { out.insert(sk) }
            }
        } else if let toggleKey = action["toggle"]?.stringValue, let sk = v5SafeKey(toggleKey) {
            out.insert(sk)
        } else if let incKey = action["inc"]?.stringValue, let sk = v5SafeKey(incKey) {
            out.insert(sk)
        } else if let type = action["type"]?.stringValue,
                  (type == "set" || type == "toggle" || type == "inc" || type == "increment"),
                  let key = action["key"]?.stringValue, let sk = v5SafeKey(key) {
            out.insert(sk)
        }
    }

    private static func collectV5StateKeys(_ node: [String: CirValue], out: inout Set<String>, depth: Int = 0) {
        guard depth <= CirLimits.maxDepth else { return }
        if let bind = node["bind"]?.stringValue, let sk = v5SafeKey(bind) {
            out.insert(sk)
        }
        if let action = node["action"]?.objectValue {
            collectActionKeys(action, out: &out)
        }
        for child in node["children"]?.arrayValue ?? [] {
            if let cObj = child.objectValue { collectV5StateKeys(cObj, out: &out, depth: depth + 1) }
        }
        for child in node["body"]?.arrayValue ?? [] {
            if let cObj = child.objectValue { collectV5StateKeys(cObj, out: &out, depth: depth + 1) }
        }
        let type = node["type"]?.stringValue?.lowercased()
        if type == "tabs" {
            for tab in (node["items"]?.arrayValue ?? node["tabs"]?.arrayValue ?? []) {
                if let tObj = tab.objectValue {
                    for child in (tObj["body"]?.arrayValue ?? tObj["children"]?.arrayValue ?? []) {
                        if let cObj = child.objectValue { collectV5StateKeys(cObj, out: &out, depth: depth + 1) }
                    }
                }
            }
        }
        if type == "list" {
            for item in node["items"]?.arrayValue ?? [] {
                if let action = item.objectValue?["action"]?.objectValue {
                    collectActionKeys(action, out: &out)
                }
            }
        }
    }

    // MARK: - Arithmetic Parser (matches parseArithToCir in v5ToCir.ts)

    private enum ArithToken {
        case num(Double)
        case ident(String)
        case op(Character)
    }

    private static func parseArithToCir(_ source: String) -> CirValue? {
        let s = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.count <= 128 else { return nil }
        let chars = Array(s)
        var tokens: [ArithToken] = []
        var i = 0
        while i < chars.count {
            let ch = chars[i]
            if ch == " " || ch == "\t" || ch == "\n" || ch == "\r" {
                i += 1; continue
            }
            if "+-*/(),".contains(ch) {
                tokens.append(.op(ch))
                i += 1; continue
            }
            if (ch >= "0" && ch <= "9") || ch == "." {
                var j = i
                var dots = 0
                while j < chars.count {
                    let c = chars[j]
                    if c >= "0" && c <= "9" {
                        j += 1
                    } else if c == ".", dots == 0 {
                        dots += 1; j += 1
                    } else {
                        break
                    }
                }
                let raw = String(chars[i..<j])
                guard raw != ".", let num = Double(raw), num.isFinite else { return nil }
                tokens.append(.num(num))
                i = j; continue
            }
            if (ch >= "a" && ch <= "z") || (ch >= "A" && ch <= "Z") || ch == "_" {
                var j = i
                while j < chars.count {
                    let c = chars[j]
                    if c.isLetter || c.isNumber || c == "_" || c == "." { j += 1 } else { break }
                }
                tokens.append(.ident(String(chars[i..<j])))
                i = j; continue
            }
            return nil
        }
        guard !tokens.isEmpty else { return nil }

        var pos = 0
        func peekOp(_ c: Character) -> Bool {
            guard pos < tokens.count, case .op(let ch) = tokens[pos] else { return false }
            return ch == c
        }

        func parseAdd(_ d: Int) -> CirValue? {
            guard d <= 12, var left = parseMul(d + 1) else { return nil }
            while pos < tokens.count, case .op(let op) = tokens[pos], (op == "+" || op == "-") {
                pos += 1
                guard let right = parseMul(d + 1) else { return nil }
                left = .array([.string(op == "+" ? "add" : "sub"), left, right])
            }
            return left
        }

        func parseMul(_ d: Int) -> CirValue? {
            guard d <= 12, var left = parseUnary(d + 1) else { return nil }
            while pos < tokens.count, case .op(let op) = tokens[pos], (op == "*" || op == "/") {
                pos += 1
                guard let right = parseUnary(d + 1) else { return nil }
                left = .array([.string(op == "*" ? "mul" : "div"), left, right])
            }
            return left
        }

        func parseUnary(_ d: Int) -> CirValue? {
            guard d <= 12, pos < tokens.count else { return nil }
            if peekOp("-") {
                pos += 1
                guard let inner = parseUnary(d + 1) else { return nil }
                return .array([.string("neg"), inner])
            }
            if peekOp("+") {
                pos += 1
                return parseUnary(d + 1)
            }
            let tok = tokens[pos]
            pos += 1
            switch tok {
            case .num(let n):
                return .number(n)
            case .op("("):
                guard let v = parseAdd(d + 1), peekOp(")") else { return nil }
                pos += 1
                return v
            case .ident(let name):
                if peekOp("(") {
                    pos += 1
                    var args: [CirValue] = []
                    if !peekOp(")") {
                        while true {
                            guard args.count < 2, let arg = parseAdd(d + 1) else { return nil }
                            args.append(arg)
                            if peekOp(",") { pos += 1; continue }
                            break
                        }
                    }
                    guard peekOp(")") else { return nil }
                    pos += 1
                    guard ["round", "floor", "ceil", "abs", "min", "max"].contains(name) else { return nil }
                    return .array([.string(name)] + args)
                }
                guard let safeName = v5SafeKey(name) else { return nil }
                return .array([.string("state"), .string(safeName)])
            default:
                return nil
            }
        }

        guard let ast = parseAdd(0), pos == tokens.count else { return nil }
        return ast
    }

    // MARK: - Template & Numeric Compilers

    private static func compileTemplate(_ tpl: String, builder b: Builder, allowStateDump: Bool = false) -> CirValue {
        guard tpl.contains("{") || tpl.contains("}") else { return .string(tpl) }
        let chars = Array(tpl)
        var parts: [CirValue] = []
        var buf = ""
        var i = 0
        func flush() {
            if !buf.isEmpty {
                parts.append(.string(buf))
                buf = ""
            }
        }
        while i < chars.count {
            let ch = chars[i]
            if ch == "{", i + 1 < chars.count, chars[i + 1] == "{" {
                buf.append("{"); i += 2; continue
            }
            if ch == "}", i + 1 < chars.count, chars[i + 1] == "}" {
                buf.append("}"); i += 2; continue
            }
            if ch == "{" {
                if let closeIdx = chars[(i + 1)...].firstIndex(of: "}"), closeIdx > i + 1 {
                    let inner = String(chars[(i + 1)..<closeIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if allowStateDump && inner == "$state" {
                        flush()
                        var lines: [CirValue] = []
                        for sk in b.stateKeys {
                            lines.append(.array([
                                .string("if"),
                                .array([.string("hasState"), .string(sk)]),
                                .array([.string("concat"), .string("\(sk): "), .array([.string("coalesce"), .array([.string("state"), .string(sk)]), .string("")]), .string("\n")]),
                                .string(""),
                            ]))
                        }
                        parts.append(lines.isEmpty ? .string("") : .array([.string("trim"), .array([.string("concat")] + lines)]))
                        i = closeIdx + 1
                        continue
                    }
                    if let safeInner = v5SafeKey(inner) {
                        flush()
                        parts.append(.array([
                            .string("if"),
                            .array([.string("hasState"), .string(safeInner)]),
                            .array([.string("coalesce"), .array([.string("state"), .string(safeInner)]), .string("")]),
                            .number(0),
                        ]))
                        i = closeIdx + 1
                        continue
                    }
                    if let arith = parseArithToCir(inner) {
                        flush()
                        parts.append(arith)
                        i = closeIdx + 1
                        continue
                    }
                }
            }
            buf.append(ch)
            i += 1
        }
        flush()
        if parts.isEmpty { return .string("") }
        if parts.count == 1, case .string = parts[0] { return parts[0] }
        let exprId = b.addExpr(.array([.string("concat")] + parts))
        return .object(["$expr": .number(Double(exprId))])
    }

    private static func compileWords(_ val: CirValue, builder b: Builder) -> CirValue {
        guard case .string(let s) = val else { return val }
        return compileTemplate(s, builder: b)
    }

    private static func compileNumeric(_ val: CirValue, builder b: Builder) -> CirValue {
        if case .number(let n) = val { return .number(n.isFinite ? n : 0) }
        guard case .string(let s) = val else { return .number(0) }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let unwrapped = (t.hasPrefix("{") && t.hasSuffix("}")) ? String(t.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) : t
        guard let ast = parseArithToCir(unwrapped) else { return .number(0) }
        return .object(["$expr": .number(Double(b.addExpr(ast)))])
    }

    private static func compilePerson(_ raw: CirValue, builder b: Builder) -> CirValue {
        if case .string(let s) = raw {
            return compileTemplate(s, builder: b)
        }
        guard var obj = raw.objectValue else { return raw }
        if let name = obj["name"] { obj["name"] = compileWords(name, builder: b) }
        return .object(obj)
    }

    private static func compileTableCell(_ raw: CirValue, builder b: Builder) -> CirValue {
        if case .string(let s) = raw { return compileTemplate(s, builder: b) }
        guard var obj = raw.objectValue else { return raw }
        if let text = obj["text"] { obj["text"] = compileWords(text, builder: b) }
        if let badge = obj["badge"] { obj["badge"] = compileWords(badge, builder: b) }
        return .object(obj)
    }

    // MARK: - When & Action Compilers

    private static func compileWhen(_ raw: String, builder b: Builder) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 80 else { return nil }
        if trimmed.hasPrefix("$size") {
            let rest = trimmed.dropFirst("$size".count).trimmingCharacters(in: .whitespaces)
            let isNeq = rest.hasPrefix("!=")
            let rhs = isNeq ? String(rest.dropFirst(2)) : (rest.hasPrefix("=") ? String(rest.dropFirst(1)) : "")
            let names = rhs.split(separator: "|").map {
                let t = $0.trimmingCharacters(in: .whitespaces)
                return t == "regular" ? "small" : t
            }.filter { !$0.isEmpty }
            let checks: [CirValue] = names.map { .array([.string("eq"), .array([.string("env"), .string("size")]), .string($0)]) }
            let matched: CirValue = checks.isEmpty ? .bool(false) : (checks.count == 1 ? checks[0] : .array([.string("or")] + checks))
            return b.addExpr(isNeq ? .array([.string("not"), matched]) : matched)
        }
        if let neqRange = trimmed.range(of: "!=") {
            let rawKey = String(trimmed[..<neqRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let expected = String(trimmed[neqRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard let key = v5SafeKey(rawKey) else { return b.addExpr(.bool(false)) }
            return b.addExpr(.array([.string("neq"), .array([.string("concat"), .array([.string("state"), .string(key)])]), .string(expected)]))
        }
        if let eqRange = trimmed.range(of: "=") {
            let rawKey = String(trimmed[..<eqRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            let expected = String(trimmed[eqRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            guard let key = v5SafeKey(rawKey) else { return b.addExpr(.bool(false)) }
            return b.addExpr(.array([.string("eq"), .array([.string("concat"), .array([.string("state"), .string(key)])]), .string(expected)]))
        }
        if trimmed.hasPrefix("!") {
            let rawKey = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
            guard let key = v5SafeKey(rawKey) else { return b.addExpr(.bool(false)) }
            return b.addExpr(.array([
                .string("or"),
                .array([.string("not"), .array([.string("state"), .string(key)])]),
                .array([.string("eq"), .array([.string("trim"), .array([.string("concat"), .array([.string("state"), .string(key)])])]), .string("")]),
            ]))
        }
        guard let key = v5SafeKey(trimmed) else { return b.addExpr(.bool(false)) }
        return b.addExpr(.array([
            .string("and"),
            .array([.string("state"), .string(key)]),
            .array([.string("neq"), .array([.string("trim"), .array([.string("concat"), .array([.string("state"), .string(key)])])]), .string("")]),
        ]))
    }

    private static func compileAction(_ action: [String: CirValue], builder b: Builder) -> Int {
        var ops: [CirValue] = []
        // Undiscriminated v5 ViewAction shapes (primary contract in v5ToCir.ts)
        if let setObj = action["set"]?.objectValue {
            for (k, v) in setObj.sorted(by: { $0.key < $1.key }) {
                if let sk = v5SafeKey(k) {
                    let exprId = b.addExpr(.array([.string("const"), .number(Double(b.addConst(v)))]))
                    ops.append(.array([.string("set"), .string(sk), .number(Double(exprId))]))
                }
            }
        } else if let toggleKey = action["toggle"]?.stringValue {
            if let sk = v5SafeKey(toggleKey) {
                ops.append(.array([.string("toggle"), .string(sk)]))
            }
        } else if let incKey = action["inc"]?.stringValue {
            if let sk = v5SafeKey(incKey) {
                let byVal = action["by"] ?? .number(1)
                let byExpr = b.addExpr(.array([.string("const"), .number(Double(b.addConst(byVal)))]))
                let minExpr: Int? = action["min"]?.numberValue.map { b.addExpr(.array([.string("const"), .number(Double(b.addConst(.number($0))))])) }
                let maxExpr: Int? = action["max"]?.numberValue.map { b.addExpr(.array([.string("const"), .number(Double(b.addConst(.number($0))))])) }
                if let maxExpr {
                    ops.append(.array([.string("inc"), .string(sk), .number(Double(byExpr)), minExpr.map { .number(Double($0)) } ?? .null, .number(Double(maxExpr))]))
                } else if let minExpr {
                    ops.append(.array([.string("inc"), .string(sk), .number(Double(byExpr)), .number(Double(minExpr))]))
                } else {
                    ops.append(.array([.string("inc"), .string(sk), .number(Double(byExpr))]))
                }
            }
        } else if let reqStr = action["request"]?.stringValue {
            let compiled = compileTemplate(reqStr, builder: b, allowStateDump: true)
            let exprId: Int
            if let ref = compiled.objectValue?["$expr"]?.numberValue, let i = CirSafeInt.exact(ref) {
                exprId = i
            } else {
                exprId = b.addExpr(.array([.string("const"), .number(Double(b.addConst(compiled)))]))
            }
            ops.append(.array([.string("request"), .number(Double(exprId))]))
        } else if let urlStr = action["openUrl"]?.stringValue {
            let exprId = b.addExpr(.array([.string("const"), .number(Double(b.addConst(.string(urlStr))))]))
            ops.append(.array([.string("openUrl"), .number(Double(exprId))]))
        } else if action["expand"] == .bool(true) {
            ops.append(.array([.string("expand")]))
        } else if action["refresh"] == .bool(true) {
            ops.append(.array([.string("refresh")]))
        } else if let type = action["type"]?.stringValue {
            // Legacy discriminated `{ type: "..." }` fallback
            switch type {
            case "set":
                if let rawKey = action["key"]?.stringValue, let sk = v5SafeKey(rawKey) {
                    let exprId = b.addExpr(.array([.string("const"), .number(Double(b.addConst(action["value"] ?? .null)))]))
                    ops.append(.array([.string("set"), .string(sk), .number(Double(exprId))]))
                }
            case "toggle":
                if let rawKey = action["key"]?.stringValue, let sk = v5SafeKey(rawKey) {
                    ops.append(.array([.string("toggle"), .string(sk)]))
                }
            case "inc", "increment":
                if let rawKey = action["key"]?.stringValue, let sk = v5SafeKey(rawKey) {
                    let byExpr = b.addExpr(.array([.string("const"), .number(Double(b.addConst(action["by"] ?? action["delta"] ?? .number(1))))]))
                    ops.append(.array([.string("inc"), .string(sk), .number(Double(byExpr))]))
                }
            case "copy":
                let compiled = compileWords(action["text"] ?? action["value"] ?? .string(""), builder: b)
                let exprId = compiled.objectValue?["$expr"]?.numberValue.flatMap(CirSafeInt.exact)
                    ?? b.addExpr(.array([.string("const"), .number(Double(b.addConst(compiled)))]))
                ops.append(.array([.string("copy"), .number(Double(exprId))]))
            case "request":
                let rawReq = action["text"]?.stringValue ?? action["prompt"]?.stringValue ?? action["value"]?.stringValue ?? ""
                let compiled = compileTemplate(rawReq, builder: b, allowStateDump: true)
                let exprId = compiled.objectValue?["$expr"]?.numberValue.flatMap(CirSafeInt.exact)
                    ?? b.addExpr(.array([.string("const"), .number(Double(b.addConst(compiled)))]))
                ops.append(.array([.string("request"), .number(Double(exprId))]))
            case "open_link", "openUrl", "link":
                let rawUrl = action["url"]?.stringValue ?? action["href"]?.stringValue ?? ""
                let exprId = b.addExpr(.array([.string("const"), .number(Double(b.addConst(.string(rawUrl))))]))
                ops.append(.array([.string("openUrl"), .number(Double(exprId))]))
            case "expand":
                ops.append(.array([.string("expand")]))
            case "refresh":
                ops.append(.array([.string("refresh")]))
            default:
                break
            }
        }
        return b.addHandler(ops)
    }

    // MARK: - SVG Conversion (default stroke: "neutral", dash -> "4 3", 64-shape cap)

    private static func convertSvgShapes(_ raw: CirValue) -> CirValue {
        guard case .array(let shapes) = raw else { return .array([]) }
        var budget = 0
        var out: [CirValue] = []
        for sh in shapes.prefix(CirLimits.maxSvgShapes) {
            guard var obj = sh.objectValue, let t = obj["type"]?.stringValue else { continue }
            let pascal: String
            switch t.lowercased() {
            case "g": pascal = "G"
            case "path": pascal = "Path"
            case "circle": pascal = "Circle"
            case "rect": pascal = "Rect"
            case "line": pascal = "Line"
            case "polyline": pascal = "Polyline"
            case "polygon": pascal = "Polygon"
            case "text": pascal = "Text"
            default: continue
            }
            let tone = obj["tone"]?.stringValue ?? "neutral"
            let filled = obj["fill"] == .bool(true)
            obj["type"] = .string(pascal)
            obj["tone"] = .string(tone)
            obj["fill"] = .string(filled ? tone : "none")
            obj["stroke"] = .string(filled ? "none" : tone)
            if obj["dash"] == .bool(true) {
                obj["strokeDasharray"] = .string("4 3")
                obj["dash"] = nil
            }
            if let children = obj["children"] {
                obj["children"] = convertSvgShapes(children)
            }
            let candidate = CirValue.object(obj)
            if CirSecurity.isSafeSvgShape(candidate, count: &budget, depth: 0) {
                out.append(candidate)
            }
        }
        return .array(out)
    }

    // MARK: - Node Compiler (1:1 with compileNode in v5ToCir.ts)

    private static func compileNode(_ node: [String: CirValue], builder b: Builder, depth: Int) -> Int? {
        guard depth <= CirLimits.maxDepth, b.nodes.count < CirLimits.maxNodes else { return nil }
        guard let rawType = node["type"]?.stringValue else { return nil }
        let whenRef = node["when"]?.stringValue.flatMap { compileWhen($0, builder: b) }.map { CirExprRef.index($0) }

        func mapChildren(_ arr: [CirValue]?) -> [Int] {
            (arr ?? []).compactMap { child in
                guard let cObj = child.objectValue else { return nil }
                return compileNode(cObj, builder: b, depth: depth + 1)
            }
        }

        switch rawType.lowercased() {
        case "surface":
            var props: [String: CirValue] = [:]
            for k in ["title", "subtitle", "meta", "badge", "source"] {
                if let v = node[k] { props[k] = compileWords(v, builder: b) }
            }
            for k in ["status", "tone", "observedAt", "icon", "density"] {
                if let v = node[k] { props[k] = v }
            }
            if let people = node["people"]?.arrayValue {
                props["people"] = .array(people.map { compilePerson($0, builder: b) })
            }
            return b.addNode(CirNode(type: .surface, when: whenRef, children: mapChildren(node["children"]?.arrayValue), each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "inset":
            var props: [String: CirValue] = [:]
            if let gap = node["gap"] { props["gap"] = gap }
            return b.addNode(CirNode(type: .inset, when: whenRef, children: mapChildren(node["children"]?.arrayValue), each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "stack":
            var props: [String: CirValue] = [:]
            if let gap = node["gap"] { props["gap"] = gap }
            if let align = node["align"] { props["align"] = align }
            return b.addNode(CirNode(type: .stack, when: whenRef, children: mapChildren(node["children"]?.arrayValue), each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "row":
            var props: [String: CirValue] = [:]
            for k in ["gap", "align", "justify", "wrap"] { if let v = node[k] { props[k] = v } }
            return b.addNode(CirNode(type: .row, when: whenRef, children: mapChildren(node["children"]?.arrayValue), each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "grid":
            var props: [String: CirValue] = [:]
            for k in ["cols", "gap"] { if let v = node[k] { props[k] = v } }
            return b.addNode(CirNode(type: .grid, when: whenRef, children: mapChildren(node["children"]?.arrayValue), each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "divider":
            return b.addNode(CirNode(type: .divider, when: whenRef, children: [], each: nil, props: [:], onPress: nil, onChange: nil, cases: [:]))

        case "text":
            var props: [String: CirValue] = [:]
            if let text = node["text"] { props["text"] = compileWords(text, builder: b) }
            for k in ["role", "tone", "muted", "bold", "lines"] { if let v = node[k] { props[k] = v } }
            if let emph = node["emphasis"]?.arrayValue {
                props["emphasis"] = .array(emph.map { compileWords($0, builder: b) })
            }
            return b.addNode(CirNode(type: .text, when: whenRef, children: [], each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "metric":
            var props: [String: CirValue] = [:]
            for k in ["label", "unit", "caption"] { if let v = node[k] { props[k] = compileWords(v, builder: b) } }
            if let v = node["value"] { props["value"] = compileWords(v, builder: b) }
            if var delta = node["delta"]?.objectValue {
                if let dv = delta["value"] { delta["value"] = compileWords(dv, builder: b) }
                props["delta"] = .object(delta)
            }
            return b.addNode(CirNode(type: .metric, when: whenRef, children: [], each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "badge":
            var props: [String: CirValue] = [:]
            if let label = node["label"] ?? node["text"] { props["label"] = compileWords(label, builder: b) }
            for k in ["status", "tone"] { if let v = node[k] { props[k] = v } }
            return b.addNode(CirNode(type: .badge, when: whenRef, children: [], each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "progress":
            var props: [String: CirValue] = [:]
            for k in ["label", "valueText"] { if let v = node[k] { props[k] = compileWords(v, builder: b) } }
            if let v = node["value"] { props["value"] = compileNumeric(v, builder: b) }
            for k in ["max", "tone", "steps"] { if let v = node[k] { props[k] = v } }
            if let segs = node["segments"]?.arrayValue {
                props["segments"] = .array(segs.map { seg in
                    guard var sObj = seg.objectValue else { return seg }
                    if let l = sObj["label"] { sObj["label"] = compileWords(l, builder: b) }
                    if let vt = sObj["valueText"] { sObj["valueText"] = compileWords(vt, builder: b) }
                    return .object(sObj)
                })
            }
            return b.addNode(CirNode(type: .progress, when: whenRef, children: [], each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "gauge":
            var props: [String: CirValue] = [:]
            if let v = node["value"] { props["value"] = compileNumeric(v, builder: b) }
            for k in ["label", "valueText"] { if let v = node[k] { props[k] = compileWords(v, builder: b) } }
            for k in ["min", "max", "style", "tone"] { if let v = node[k] { props[k] = v } }
            if let ends = node["ends"]?.arrayValue {
                props["ends"] = .array(ends.map { compileWords($0, builder: b) })
            }
            return b.addNode(CirNode(type: .gauge, when: whenRef, children: [], each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "kv":
            var props: [String: CirValue] = [:]
            if let items = node["items"]?.arrayValue {
                props["items"] = .array(items.map { item in
                    guard var iObj = item.objectValue else { return item }
                    if let l = iObj["label"] { iObj["label"] = compileWords(l, builder: b) }
                    if let v = iObj["value"] { iObj["value"] = compileWords(v, builder: b) }
                    if let badge = iObj["badge"] { iObj["badge"] = compileWords(badge, builder: b) }
                    return .object(iObj)
                })
            }
            return b.addNode(CirNode(type: .kv, when: whenRef, children: [], each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "table":
            var props: [String: CirValue] = [:]
            if let cols = node["columns"]?.arrayValue {
                props["columns"] = .array(cols.map { compileWords($0, builder: b) })
            }
            if let rows = node["rows"]?.arrayValue {
                props["rows"] = .array(rows.map { row in
                    guard case .array(let cells) = row else { return row }
                    return .array(cells.map { compileTableCell($0, builder: b) })
                })
            }
            if let align = node["align"] { props["align"] = align }
            return b.addNode(CirNode(type: .table, when: whenRef, children: [], each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "list":
            var props: [String: CirValue] = [:]
            if let marker = node["marker"] { props["marker"] = marker }
            if let items = node["items"]?.arrayValue {
                props["items"] = .array(items.compactMap { rawItem in
                    guard let it = rawItem.objectValue else { return nil }
                    var out: [String: CirValue] = [:]
                    if let w = it["when"]?.stringValue, let wId = compileWhen(w, builder: b) {
                        out["when"] = .number(Double(wId))
                    }
                    for k in ["title", "subtitle", "detail", "lead", "meta", "badge"] {
                        if let v = it[k] { out[k] = compileWords(v, builder: b) }
                    }
                    for k in ["icon", "status", "tone", "at"] {
                        if let v = it[k] { out[k] = v }
                    }
                    if let people = it["people"]?.arrayValue {
                        out["people"] = .array(people.map { compilePerson($0, builder: b) })
                    }
                    if let action = it["action"]?.objectValue {
                        out["onPress"] = .number(Double(compileAction(action, builder: b)))
                    }
                    return .object(out)
                })
            }
            return b.addNode(CirNode(type: .list, when: whenRef, children: mapChildren(node["children"]?.arrayValue), each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "chart":
            var props: [String: CirValue] = [:]
            for k in ["title", "unit"] { if let v = node[k] { props[k] = compileWords(v, builder: b) } }
            for k in ["chart", "labels", "values", "from", "max", "highlight", "tone", "series"] {
                if let v = node[k] { props[k] = v }
            }
            return b.addNode(CirNode(type: .chart, when: whenRef, children: [], each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "range_bar", "rangebar":
            var props: [String: CirValue] = [:]
            if let l = node["label"] { props["label"] = compileWords(l, builder: b) }
            for k in ["min", "max", "ticks"] { if let v = node[k] { props[k] = v } }
            if let ranges = node["ranges"]?.arrayValue {
                props["ranges"] = .array(ranges.map { rg in
                    guard var rObj = rg.objectValue else { return rg }
                    if let l = rObj["label"] { rObj["label"] = compileWords(l, builder: b) }
                    return .object(rObj)
                })
            }
            return b.addNode(CirNode(type: .rangeBar, when: whenRef, children: [], each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "tabs":
            var props: [String: CirValue] = [:]
            if let id = node["id"] { props["id"] = id }
            if let bind = node["bind"]?.stringValue, let sk = v5SafeKey(bind) { props["bind"] = .string(sk) }
            if let active = node["active"] { props["active"] = active }
            let rawTabs = node["items"]?.arrayValue ?? node["tabs"]?.arrayValue ?? []
            var tabIds: [Int] = []
            for rawTab in rawTabs {
                guard let tabObj = rawTab.objectValue else { continue }
                var tProps: [String: CirValue] = [:]
                if let id = tabObj["id"] { tProps["id"] = id }
                if let l = tabObj["label"] { tProps["label"] = compileWords(l, builder: b) }
                if let badge = tabObj["badge"] { tProps["badge"] = compileWords(badge, builder: b) }
                let kids = mapChildren(tabObj["body"]?.arrayValue ?? tabObj["children"]?.arrayValue)
                tabIds.append(b.addNode(CirNode(type: .tab, when: nil, children: kids, each: nil, props: tProps, onPress: nil, onChange: nil, cases: [:])))
            }
            return b.addNode(CirNode(type: .tabs, when: whenRef, children: tabIds, each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "collapse":
            var props: [String: CirValue] = [:]
            if let t = node["title"] ?? node["label"] { props["title"] = compileWords(t, builder: b) }
            if let sub = node["subtitle"] { props["subtitle"] = compileWords(sub, builder: b) }
            if let open = node["open"] { props["open"] = open }
            if let bind = node["bind"]?.stringValue, let sk = v5SafeKey(bind) { props["bind"] = .string(sk) }
            let kids = mapChildren(node["body"]?.arrayValue ?? node["children"]?.arrayValue)
            return b.addNode(CirNode(type: .collapse, when: whenRef, children: kids, each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "toggle":
            var props: [String: CirValue] = [:]
            if let bind = node["bind"]?.stringValue, let sk = v5SafeKey(bind) { props["bind"] = .string(sk) }
            if let l = node["label"] { props["label"] = compileWords(l, builder: b) }
            if let note = node["note"] { props["note"] = compileWords(note, builder: b) }
            if let style = node["style"] { props["style"] = style }
            return b.addNode(CirNode(type: .toggle, when: whenRef, children: [], each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "slider", "stepper":
            var props: [String: CirValue] = [:]
            if let bind = node["bind"]?.stringValue, let sk = v5SafeKey(bind) { props["bind"] = .string(sk) }
            if let l = node["label"] { props["label"] = compileWords(l, builder: b) }
            if let u = node["unit"] { props["unit"] = compileWords(u, builder: b) }
            for k in ["min", "max", "step"] { if let v = node[k] { props[k] = v } }
            let kind: CirNodeKind = rawType.lowercased() == "slider" ? .slider : .stepper
            return b.addNode(CirNode(type: kind, when: whenRef, children: [], each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "segmented":
            var props: [String: CirValue] = [:]
            if let bind = node["bind"]?.stringValue, let sk = v5SafeKey(bind) { props["bind"] = .string(sk) }
            if let l = node["label"] { props["label"] = compileWords(l, builder: b) }
            if let opts = node["options"]?.arrayValue {
                props["options"] = .array(opts.map { opt in
                    guard var oObj = opt.objectValue else { return opt }
                    if let l = oObj["label"] { oObj["label"] = compileWords(l, builder: b) }
                    return .object(oObj)
                })
            }
            return b.addNode(CirNode(type: .segmented, when: whenRef, children: [], each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "diff":
            var props: [String: CirValue] = ["mode": .string("text")]
            if let t = node["title"] { props["title"] = compileWords(t, builder: b) }
            if let segs = node["segments"] { props["segments"] = segs }
            return b.addNode(CirNode(type: .diff, when: whenRef, children: [], each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "svg":
            var props: [String: CirValue] = [:]
            if let vb = node["viewBox"] { props["viewBox"] = vb }
            if let al = node["ariaLabel"] { props["ariaLabel"] = al }
            props["shapes"] = convertSvgShapes(node["shapes"] ?? .array([]))
            return b.addNode(CirNode(type: .svg, when: whenRef, children: [], each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "button":
            var props: [String: CirValue] = [:]
            if let l = node["label"] { props["label"] = compileWords(l, builder: b) }
            if let v = node["variant"] { props["variant"] = v }
            let onPress = node["action"]?.objectValue.map { compileAction($0, builder: b) }
            return b.addNode(CirNode(type: .button, when: whenRef, children: [], each: nil, props: props, onPress: onPress, onChange: nil, cases: [:]))

        case "link", "link_card", "linkcard":
            var props: [String: CirValue] = ["compact": .bool(true)]
            if let l = node["label"] ?? node["title"] { props["title"] = compileWords(l, builder: b) }
            if let h = node["href"] ?? node["url"] { props["href"] = h }
            if let d = node["detail"] { props["detail"] = compileWords(d, builder: b) }
            return b.addNode(CirNode(type: .linkCard, when: whenRef, children: [], each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "media":
            var props: [String: CirValue] = [:]
            for k in ["src", "alt", "caption", "width", "height", "aspectRatio"] {
                if let v = node[k] { props[k] = v }
            }
            return b.addNode(CirNode(type: .media, when: whenRef, children: [], each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "clock":
            var props: [String: CirValue] = [:]
            for k in ["time", "showSeconds", "label"] { if let v = node[k] { props[k] = v } }
            return b.addNode(CirNode(type: .clock, when: whenRef, children: [], each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        case "input":
            var props: [String: CirValue] = [:]
            if let bind = node["bind"]?.stringValue, let sk = v5SafeKey(bind) { props["bind"] = .string(sk) }
            for k in ["label", "placeholder", "clearable"] { if let v = node[k] { props[k] = v } }
            return b.addNode(CirNode(type: .input, when: whenRef, children: [], each: nil, props: props, onPress: nil, onChange: nil, cases: [:]))

        default:
            return nil
        }
    }
}
