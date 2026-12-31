import SwiftUI
import UIKit
import XCTest
@testable import Comma

@MainActor final class CirEngineTests: XCTestCase {
    private static let fixedNowMs: Double = 1_798_500_000_000

    private func evalProp(_ payload: CirPayload, prop: CirValue, env: CirEnv) -> CirValue {
        if let idx = prop.objectValue?["$expr"]?.numberValue.flatMap(CirSafeInt.exact) {
            return CirVM.evalExpr(payload, expr: .index(idx), env: env).value
        }
        return prop
    }

    // MARK: - Decoding & Static Security Validation

    func testValidatesHeaderAndRejectsMalformedPayloads() {
        XCTAssertNil(CirPayloadDecoder.decode(raw: nil))
        XCTAssertNil(CirPayloadDecoder.decode(raw: "not-an-object"))
        XCTAssertNil(CirPayloadDecoder.decode(raw: ["version": 6, "format": "cir/1", "nodes": [], "root": 0]))

        // Out-of-bounds root index
        let badRoot: [String: Any] = [
            "version": 6, "format": "cir/1", "summary": "Bad",
            "consts": [], "data": [:], "state": [:], "exprs": [], "handlers": [],
            "nodes": [["type": "Text", "props": ["text": "Hi"]]],
            "root": 3,
        ]
        XCTAssertNil(CirPayloadDecoder.decode(raw: badRoot))

        // Cyclic expression reference
        let cyclicExpr: [String: Any] = [
            "version": 6, "format": "cir/1", "summary": "Cycle",
            "consts": [], "data": [:], "state": [:],
            "exprs": [["ref", 1], ["ref", 0]],
            "handlers": [],
            "nodes": [["type": "Text", "props": ["text": ["$expr": 0]]]],
            "root": 0,
        ]
        XCTAssertNil(CirPayloadDecoder.decode(raw: cyclicExpr))

        // Cyclic node graph
        let cyclicNode: [String: Any] = [
            "version": 6, "format": "cir/1", "summary": "Cycle",
            "consts": [], "data": [:], "state": [:], "exprs": [], "handlers": [],
            "nodes": [
                ["type": "Stack", "children": [1]],
                ["type": "Stack", "children": [0]],
            ],
            "root": 0,
        ]
        XCTAssertNil(CirPayloadDecoder.decode(raw: cyclicNode))
    }

    func testSecurityBoundariesRejectForbiddenKeysUnsafeUrlsAndUnsafeSvg() {
        // Forbidden state keys
        XCTAssertFalse(CirSecurity.isValidStateKey("__proto__"))
        XCTAssertFalse(CirSecurity.isValidStateKey("constructor"))
        XCTAssertFalse(CirSecurity.isValidStateKey("prototype"))
        XCTAssertTrue(CirSecurity.isValidStateKey("active_tab"))

        // URL allowlist (HTTPS only, public hosts only — rejects loopback/private/local/single-label/userinfo)
        XCTAssertTrue(CirSecurity.isSafeHttpsUrl("https://comma.surf/docs"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("http://comma.surf/docs"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("javascript:alert(1)"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("file:///etc/passwd"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://user:pass@comma.surf"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://localhost/admin"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://printer.local/status"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://intranet/secret"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://127.0.0.1/metrics"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://10.0.0.1/metrics"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://192.168.1.1/metrics"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://169.254.169.254/latest"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://172.16.0.1/metrics"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://100.64.0.1/metrics"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://[::1]/metrics"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://[fe80::1]/metrics"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://[fc00::1]/metrics"))
        // Shorthand / hex / octal / non-canonical IPv6 / NAT64 / zone-id / numeric-TLD bypass attempts
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://127.1/secret"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://169.254.43518/latest"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://0x7f.0.0.1/secret"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://0177.0.0.1/secret"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://[0::1]/secret"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://[::01]/secret"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://[::ffff:127.0.0.1]/secret"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://[64:ff9b::169.254.169.254]/latest"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://[fe80::1%25en0]/secret"))
        XCTAssertFalse(CirSecurity.isSafeHttpsUrl("https://foo.123/path"))
        XCTAssertTrue(CirSecurity.isSafeHttpsUrl("https://1.1.1.1/dns"))
        XCTAssertTrue(CirSecurity.isSafeHttpsUrl("https://[2606:4700:4700::1111]/dns"))

        // Media allowlist (only /v1/comma/cas/ui/... 18...1024 chars & public https://)
        XCTAssertTrue(CirSecurity.isSignedCasUiMediaPath("/v1/comma/cas/ui/abc123/img.png"))
        XCTAssertFalse(CirSecurity.isSignedCasUiMediaPath("/v1/comma/cas/ui/"))
        XCTAssertFalse(CirSecurity.isSignedCasUiMediaPath("/v1/comma/other/abc123/img.png"))
        XCTAssertFalse(CirSecurity.isSafeMediaSrc("/v1/comma/cas/ui/../secret"))
        XCTAssertFalse(CirSecurity.isSafeMediaSrc("/v1/comma/cas/ui/%2e%2e/secret"))
        XCTAssertFalse(CirSecurity.isSafeMediaSrc("/v1/comma/cas/ui/abc?sig=1"))
        XCTAssertFalse(CirSecurity.isSafeMediaSrc("http://example.com/a.png"))
        XCTAssertFalse(CirSecurity.isSafeMediaSrc("https://127.0.0.1/a.png"))
        XCTAssertTrue(CirSecurity.isSafeMediaSrc("https://example.com/a.png"))

        // Linear SVG transform parser (rejects >128 chars, >4 ops, and malformed transforms without backtracking)
        XCTAssertNotNil(CirSecurity.parseSvgTransforms("translate(10, 20) rotate(45) scale(1.5)"))
        XCTAssertNil(CirSecurity.parseSvgTransforms(String(repeating: "translate(1,1) ", count: 20)))
        XCTAssertNil(CirSecurity.parseSvgTransforms("matrix(1,0,0,1,0,0)"))
        XCTAssertNil(CirSecurity.parseSvgTransforms("translate(1,2) translate(1,2) translate(1,2) translate(1,2) translate(1,2)"))

        // Unsafe SVG shape (script / foreignObject / image / use)
        var count = 0
        XCTAssertFalse(CirSecurity.isSafeSvgShape(.object(["type": .string("script")]), count: &count))
        count = 0
        XCTAssertFalse(CirSecurity.isSafeSvgShape(.object(["type": .string("foreignObject")]), count: &count))
        count = 0
        XCTAssertTrue(CirSecurity.isSafeSvgShape(
            .object(["type": .string("Circle"), "cx": .number(12), "cy": .number(12), "r": .number(8), "fill": .string("brand")]),
            count: &count
        ))
    }

    func testFiniteOverflowNumbersNeverTrap() throws {
        // CirSafeInt boundary checks
        XCTAssertNil(CirSafeInt.exact(1e20))
        XCTAssertNil(CirSafeInt.exact(-1e20))
        XCTAssertNil(CirSafeInt.exact(.nan))
        XCTAssertNil(CirSafeInt.exact(.infinity))
        XCTAssertEqual(CirSafeInt.clamped(1e20, min: 0, max: 20), 20)
        XCTAssertEqual(CirSafeInt.clamped(-1e20, min: -10, max: 10), -10)
        XCTAssertEqual(CirSafeInt.clamped(.nan, min: 1, max: 5), 1)
        XCTAssertNil(CirSafeInt.exactIndex(1e20, upperBound: 10))
        XCTAssertNil(CirSafeInt.exactIndex(-1, upperBound: 10))

        // Malformed payload with 1e20 root / child / expr indices must return nil, never crash
        let hugeRoot: [String: Any] = [
            "version": 6, "format": "cir/1", "summary": "Huge",
            "consts": [], "data": [:], "state": [:], "exprs": [], "handlers": [],
            "nodes": [["type": "Text", "props": ["text": "Hi"]]],
            "root": 1e20,
        ]
        XCTAssertNil(CirPayloadDecoder.decode(raw: hugeRoot))

        // Malformed payload with 1e20 expr indices must be statically rejected (nil), never trap
        let hugeExprIdx: [String: Any] = [
            "version": 6, "format": "cir/1", "summary": "Huge expr",
            "consts": ["ok"], "data": [:], "state": [:],
            "exprs": [["const", 1e20], ["ref", 1e20]],
            "handlers": [],
            "nodes": [["type": "Text", "props": ["text": "ok"]]],
            "root": 0,
        ]
        XCTAssertNil(CirPayloadDecoder.decode(raw: hugeExprIdx))

        // VM expressions with 1e20 in slice / fmtNum / round / get must not trap
        let vmRaw: [String: Any] = [
            "version": 6, "format": "cir/1", "summary": "Overflow VM",
            "consts": ["ok"], "data": ["arr": [1, 2, 3]], "state": [:],
            "exprs": [
                ["slice", "abcdef", -1e20, 1e20],
                ["fmtNum", 12.345, 1e20],
                ["round", 12.345, 1e20],
                ["get", ["data", "arr"], 1e20],
            ],
            "handlers": [],
            "nodes": [
                ["type": "Grid", "props": ["cols": 1e20], "children": [1]],
                ["type": "Text", "props": ["text": "ok", "lines": 1e20]],
            ],
            "root": 0,
        ]
        let payload = try XCTUnwrap(CirPayloadDecoder.decode(raw: vmRaw))
        let env = CirEnv(size: .chat, nowMs: Self.fixedNowMs, state: [:])
        XCTAssertEqual(CirVM.evalExpr(payload, expr: .index(0), env: env).value, .string("abcdef"))
        XCTAssertEqual(CirVM.evalExpr(payload, expr: .index(1), env: env).value, .string("12.345000"))
        XCTAssertEqual(CirVM.evalExpr(payload, expr: .index(2), env: env).value, .number(12.345))
        XCTAssertEqual(CirVM.evalExpr(payload, expr: .index(3), env: env).value, .null)

        // R3 VM parity: get([10,20], 1.9) -> 20, relTime(500) at now=0 -> "just now", scalar string equality
        let parityRaw: [String: Any] = [
            "version": 6, "format": "cir/1", "summary": "R3 parity",
            "consts": [], "data": ["nums": [10, 20]], "state": [:],
            "exprs": [
                ["get", ["data", "nums"], 1.9],
                ["relTime", 500],
                ["eq", "\u{00E9}", "e\u{0301}"],
            ],
            "handlers": [],
            "nodes": [["type": "Text", "props": ["text": "ok"]]],
            "root": 0,
        ]
        let parityPayload = try XCTUnwrap(CirPayloadDecoder.decode(raw: parityRaw))
        let zeroNowEnv = CirEnv(size: .chat, nowMs: 0, state: [:])
        XCTAssertEqual(CirVM.evalExpr(parityPayload, expr: .index(0), env: zeroNowEnv).value, .number(20))
        XCTAssertEqual(CirVM.evalExpr(parityPayload, expr: .index(1), env: zeroNowEnv).value, .string("just now"))
        XCTAssertEqual(CirVM.evalExpr(parityPayload, expr: .index(2), env: zeroNowEnv).value, .bool(false))

        // Native CIR ["eq", ["env", "size"], "regular"] maps "regular" -> "small" bidirectionally only on .small
        let sizeEqRaw: [String: Any] = [
            "version": 6, "format": "cir/1", "summary": "Size regular eq",
            "consts": [], "data": [:], "state": [:],
            "exprs": [
                ["eq", ["env", "size"], "regular"],
                ["eq", "regular", ["env", "size"]],
                ["neq", ["env", "size"], "regular"],
            ],
            "handlers": [],
            "nodes": [["type": "Text", "props": ["text": "ok"]]],
            "root": 0,
        ]
        let sizeEqPayload = try XCTUnwrap(CirPayloadDecoder.decode(raw: sizeEqRaw))
        let smallEnv = CirEnv(size: .small, nowMs: Self.fixedNowMs, state: [:])
        let mediumEnv = CirEnv(size: .medium, nowMs: Self.fixedNowMs, state: [:])
        XCTAssertEqual(CirVM.evalExpr(sizeEqPayload, expr: .index(0), env: smallEnv).value, .bool(true))
        XCTAssertEqual(CirVM.evalExpr(sizeEqPayload, expr: .index(1), env: smallEnv).value, .bool(true))
        XCTAssertEqual(CirVM.evalExpr(sizeEqPayload, expr: .index(2), env: smallEnv).value, .bool(false))
        XCTAssertEqual(CirVM.evalExpr(sizeEqPayload, expr: .index(0), env: mediumEnv).value, .bool(false))
        XCTAssertEqual(CirVM.evalExpr(sizeEqPayload, expr: .index(1), env: mediumEnv).value, .bool(false))
        XCTAssertEqual(CirVM.evalExpr(sizeEqPayload, expr: .index(2), env: mediumEnv).value, .bool(true))

        // Rendering Grid cols:1e20 and Text lines:1e20 must not trap
        let img = renderView(CirCardView(payload: payload, size: .chat, nowOverrideMs: Self.fixedNowMs), width: 320, style: .light)
        XCTAssertGreaterThan(img.size.height, 20)
    }

    func testSvgPathParserTerminatesOnMalformedInputAndSupportsSmoothAndArcCommands() {
        // Adversarial inputs that previously caused infinite loops on @MainActor
        _ = CirSvgPathParser.parse("S.")
        _ = CirSvgPathParser.parse("Z.")
        _ = CirSvgPathParser.parse("M0,0S--1,2")
        _ = CirSvgPathParser.parse("M0,0 A 5 5 0 0 1")
        _ = CirSvgPathParser.parse("   ...")

        // Valid S/s, T/t, A/a commands produce non-empty paths
        let smoothCubic = CirSvgPathParser.parse("M 0 10 C 10 0 20 0 30 10 S 50 20 60 10 s 20 -10 30 0")
        XCTAssertFalse(smoothCubic.isEmpty)

        let smoothQuad = CirSvgPathParser.parse("M 0 10 Q 15 0 30 10 T 60 10 t 30 0")
        XCTAssertFalse(smoothQuad.isEmpty)

        let arcPath = CirSvgPathParser.parse("M 10 50 A 25 25 0 1 1 60 50 a 15 10 30 0 0 30 0 Z")
        XCTAssertFalse(arcPath.isEmpty)

        // Adjacent commands without whitespace (Z followed immediately by M) must consume 1 command per step
        let adjacentSubpaths = CirSvgPathParser.parse("M0 0L1 1ZM10 10L11 11Z")
        XCTAssertGreaterThanOrEqual(adjacentSubpaths.boundingRect.maxX, 11)
        XCTAssertGreaterThanOrEqual(adjacentSubpaths.boundingRect.maxY, 11)
    }

    func testConformanceVectors128of128() throws {
        // Locate clients/packages/chat-contract/src/dynamic-ui/conformance/cir-v1-vectors.json via #filePath
        let testFile = URL(fileURLWithPath: #filePath)
        let clientsDir = testFile
            .deletingLastPathComponent() // Remote
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // apple
            .deletingLastPathComponent() // apps
            .deletingLastPathComponent() // clients
        let vectorsURL = clientsDir.appendingPathComponent(
            "packages/chat-contract/src/dynamic-ui/conformance/cir-v1-vectors.json"
        )
        let rawData = try Data(contentsOf: vectorsURL)
        let rootObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: rawData) as? [String: Any])
        let defaultNowMs = (rootObj["nowMs"] as? NSNumber)?.doubleValue ?? Self.fixedNowMs

        let exprVectors = try XCTUnwrap(rootObj["exprVectors"] as? [[String: Any]])
        let handlerVectors = try XCTUnwrap(rootObj["handlerVectors"] as? [[String: Any]])
        let v5Vectors = try XCTUnwrap(rootObj["v5ToCirVectors"] as? [[String: Any]])
        let total = exprVectors.count + handlerVectors.count + v5Vectors.count
        XCTAssertEqual(total, 128, "Expected 128 conformance vectors in cir-v1-vectors.json")

        var failures: [String] = []

        // 1. Expression vectors (122)
        for vec in exprVectors {
            let id = vec["id"] as? String ?? "?"
            let consts = (vec["consts"] as? [Any] ?? []).map { CirValue.from(json: $0) }
            let dataObj = CirValue.from(json: vec["data"]).objectValue ?? [:]
            let rawState = CirValue.from(json: vec["state"]).objectValue ?? [:]
            var exprsArr: [CirValue] = (vec["exprs"] as? [Any] ?? []).map { CirValue.from(json: $0) }
            let targetRef: CirExprRef
            if let exprId = (vec["exprId"] as? NSNumber)?.intValue {
                targetRef = .index(exprId)
            } else {
                exprsArr.append(CirValue.from(json: vec["expr"]))
                targetRef = .index(exprsArr.count - 1)
            }

            let payload = CirPayload(
                version: 6, format: "cir/1", summary: id,
                title: nil, icon: nil, source: nil, observedAt: nil, streaming: false, clock: .none,
                consts: consts, data: dataObj, state: [:], exprs: exprsArr, handlers: [],
                nodes: [CirNode(type: .text, when: nil, children: [], each: nil, props: [:], onPress: nil, onChange: nil, cases: [:])],
                root: 0
            )
            let size = (vec["size"] as? String).flatMap { CirSize(rawValue: $0) } ?? .chat
            let nowMs = (vec["now"] as? NSNumber)?.doubleValue ?? defaultNowMs
            let item = vec["item"] != nil ? CirValue.from(json: vec["item"]) : .null
            let index = (vec["index"] as? NSNumber)?.intValue ?? 0
            let maxFuel = (vec["maxFuel"] as? NSNumber)?.intValue ?? CirLimits.maxFuel

            let env = CirEnv(size: size, nowMs: nowMs, state: rawState, item: item, index: index)
            let res = CirVM.evalExpr(payload, expr: targetRef, env: env, maxFuel: maxFuel)

            if let expectExhausted = vec["expectExhausted"] as? Bool {
                if res.exhausted != expectExhausted {
                    failures.append("expr[\(id)]: exhausted=\(res.exhausted) expected=\(expectExhausted)")
                }
            }
            if vec.keys.contains("expect") {
                let expected = CirValue.from(json: vec["expect"])
                if res.value != expected {
                    failures.append("expr[\(id)]: got=\(res.value) expected=\(expected)")
                }
            }
        }

        // 2. Handler vectors (5)
        for vec in handlerVectors {
            let id = vec["id"] as? String ?? "?"
            let consts = (vec["consts"] as? [Any] ?? []).map { CirValue.from(json: $0) }
            let exprsArr = (vec["exprs"] as? [Any] ?? []).map { CirValue.from(json: $0) }
            let handlerOps = (vec["handler"] as? [Any] ?? []).map { CirValue.from(json: $0) }
            let rawState = CirValue.from(json: vec["state"]).objectValue ?? [:]
            var slots: [String: CirStateSlot] = [:]
            for (k, v) in rawState {
                slots[k] = CirStateSlot(type: .any, initValue: v, persist: true)
            }
            let payload = CirPayload(
                version: 6, format: "cir/1", summary: id,
                title: nil, icon: nil, source: nil, observedAt: nil, streaming: false, clock: .none,
                consts: consts, data: [:], state: slots, exprs: exprsArr, handlers: [handlerOps],
                nodes: [CirNode(type: .text, when: nil, children: [], each: nil, props: [:], onPress: nil, onChange: nil, cases: [:])],
                root: 0
            )
            let env = CirEnv(size: .chat, nowMs: defaultNowMs, state: rawState)
            let res = CirVM.runHandler(payload, handlerIndex: 0, env: env)

            if let expectChanged = vec["expectChanged"] as? Bool, res.stateChanged != expectChanged {
                failures.append("handler[\(id)]: stateChanged=\(res.stateChanged) expected=\(expectChanged)")
            }
            if let expectState = CirValue.from(json: vec["expectState"]).objectValue, res.nextState != expectState {
                failures.append("handler[\(id)]: nextState=\(res.nextState) expected=\(expectState)")
            }
            if let expectCopied = vec["expectCopied"] as? String, res.copied != expectCopied {
                failures.append("handler[\(id)]: copied=\(String(describing: res.copied)) expected=\(expectCopied)")
            }
            if let expectRequest = vec["expectRequest"] as? String, res.request != expectRequest {
                failures.append("handler[\(id)]: request=\(String(describing: res.request)) expected=\(expectRequest)")
            }
        }

        // 3. v5ToCir vectors (1)
        for vec in v5Vectors {
            let id = vec["id"] as? String ?? "?"
            guard let cir = CirPayloadDecoder.decode(raw: vec["v5"]) else {
                failures.append("v5[\(id)]: failed to decode")
                continue
            }
            let rootNode = cir.nodes[cir.root]
            if let expectRootType = vec["expectRootType"] as? String, rootNode.type.rawValue != expectRootType {
                failures.append("v5[\(id)]: rootType=\(rootNode.type.rawValue) expected=\(expectRootType)")
            }
            let size = (vec["size"] as? String).flatMap { CirSize(rawValue: $0) } ?? .large
            let state = CirVM.initState(cir)
            let env = CirEnv(size: size, nowMs: defaultNowMs, state: state)

            if let textNode = cir.nodes.first(where: { $0.type == .text }) {
                if let expectWhen = vec["expectWhenTrue"] as? Bool {
                    let whenOk = textNode.when.map { CirVM.toBool(CirVM.evalExpr(cir, expr: $0, env: env).value) } ?? true
                    if whenOk != expectWhen {
                        failures.append("v5[\(id)]: when=\(whenOk) expected=\(expectWhen)")
                    }
                }
                if let expectTotal = vec["expectTotalText"] as? String, let textProp = textNode.props["text"] {
                    let evaluated = CirVM.toStr(evalProp(cir, prop: textProp, env: env))
                    if evaluated != expectTotal {
                        failures.append("v5[\(id)]: totalText=\(evaluated) expected=\(expectTotal)")
                    }
                }
            } else {
                failures.append("v5[\(id)]: missing Text node")
            }

            if let expectDays = (vec["expectDaysAfterInc"] as? NSNumber)?.doubleValue {
                if let btn = cir.nodes.first(where: { $0.type == .button }), let hIdx = btn.onPress {
                    let hRes = CirVM.runHandler(cir, handlerIndex: hIdx, env: env)
                    if hRes.nextState["days"] != .number(expectDays) {
                        failures.append("v5[\(id)]: daysAfterInc=\(String(describing: hRes.nextState["days"])) expected=\(expectDays)")
                    }
                } else {
                    failures.append("v5[\(id)]: missing Button handler")
                }
            }
        }

        XCTAssertTrue(failures.isEmpty, "Conformance vector mismatches (\(failures.count)/128):\n" + failures.joined(separator: "\n"))
    }

    func testPhoneDynamicUISupportsCirVersion6() throws {
        let v6 = try XCTUnwrap(PhoneDynamicUI([
            "contentId": "cir-1", "conversationId": "c1", "messageId": "m1",
            "attachmentIndex": 0, "version": 6, "summary": "Live metrics",
        ] as NSDictionary))
        XCTAssertTrue(v6.isSupported)

        let v7 = try XCTUnwrap(PhoneDynamicUI([
            "contentId": "cir-future", "conversationId": "c1", "messageId": "m1",
            "attachmentIndex": 0, "version": 7, "summary": "Future",
        ] as NSDictionary))
        XCTAssertFalse(v7.isSupported)
    }

    func testMatchLegacyRegularFallbackOnMediumAndRenderBudgetCap() {
        // Exact MATCH_CASE_FALLBACK contract from chat-contract viewTree.ts across all 5 sizes:
        // small: ["small", "regular", "default"]
        // medium: ["medium", "regular", "small", "default", "large"]
        // large: ["large", "default"]
        // expanded: ["expanded", "default", "large"]
        // chat: ["chat", "default", "expanded", "large"]
        let legacyRegular = ["regular": [1]]
        XCTAssertEqual(CirMatchResolver.resolve(cases: legacyRegular, size: .small), [1])
        XCTAssertEqual(CirMatchResolver.resolve(cases: legacyRegular, size: .medium), [1])
        XCTAssertNil(CirMatchResolver.resolve(cases: legacyRegular, size: .large))
        XCTAssertNil(CirMatchResolver.resolve(cases: legacyRegular, size: .chat))
        XCTAssertNil(CirMatchResolver.resolve(cases: legacyRegular, size: .expanded))

        let withDefault = ["small": [1], "large": [3], "expanded": [4], "default": [9]]
        XCTAssertEqual(CirMatchResolver.resolve(cases: withDefault, size: .small), [1])
        XCTAssertEqual(CirMatchResolver.resolve(cases: withDefault, size: .medium), [1])
        XCTAssertEqual(CirMatchResolver.resolve(cases: withDefault, size: .large), [3])
        XCTAssertEqual(CirMatchResolver.resolve(cases: withDefault, size: .chat), [9])
        XCTAssertEqual(CirMatchResolver.resolve(cases: withDefault, size: .expanded), [4])

        let withoutDefault = ["small": [1], "large": [3], "expanded": [4]]
        XCTAssertEqual(CirMatchResolver.resolve(cases: withoutDefault, size: .medium), [1])
        XCTAssertEqual(CirMatchResolver.resolve(cases: withoutDefault, size: .chat), [4])
        XCTAssertEqual(CirMatchResolver.resolve(cases: ["small": [1]], size: .medium), [1])

        // Full Medium priority chain: medium > regular > small > default > large
        XCTAssertEqual(CirMatchResolver.resolve(cases: ["medium": [2], "regular": [1], "small": [5], "default": [9], "large": [3]], size: .medium), [2])
        XCTAssertEqual(CirMatchResolver.resolve(cases: ["regular": [1], "small": [5], "default": [9], "large": [3]], size: .medium), [1])
        XCTAssertEqual(CirMatchResolver.resolve(cases: ["small": [5], "default": [9], "large": [3]], size: .medium), [5])
        XCTAssertEqual(CirMatchResolver.resolve(cases: ["default": [9], "large": [3]], size: .medium), [9])
        XCTAssertEqual(CirMatchResolver.resolve(cases: ["large": [3]], size: .medium), [3])
        // Expanded & Chat fallback to large
        XCTAssertEqual(CirMatchResolver.resolve(cases: ["large": [3]], size: .expanded), [3])
        XCTAssertEqual(CirMatchResolver.resolve(cases: ["large": [3]], size: .chat), [3])

        // Unknown node kind must fail closed (nil), never crash
        let unknownNode: [String: Any] = [
            "version": 6, "format": "cir/1", "summary": "Unknown",
            "consts": [], "data": [:], "state": [:], "exprs": [], "handlers": [],
            "nodes": [["type": "FutureUnsupportedNode", "props": [:]]],
            "root": 0,
        ]
        XCTAssertNil(CirPayloadDecoder.decode(raw: unknownNode))

        // Render budget strictly caps total rendered nodes
        let budget = CirRenderBudget(limit: 3)
        XCTAssertTrue(budget.claim())
        XCTAssertTrue(budget.claim())
        XCTAssertTrue(budget.claim())
        XCTAssertFalse(budget.claim())
        XCTAssertEqual(budget.rendered, 3)
    }

    // MARK: - CIR-VM Expression, Fuel & Handler Execution

    func testCirVmExpressionsAndFuelExhaustion() throws {
        let raw: [String: Any] = [
            "version": 6, "format": "cir/1", "summary": "VM test",
            "consts": ["USD", 3, 0, 10],
            "data": [
                "items": [
                    ["name": "API", "ms": 42],
                    ["name": "DB", "ms": 18],
                    ["name": "Edge", "ms": 9],
                ],
            ],
            "state": [
                "count": ["type": "number", "init": 2, "persist": true],
                "secret": ["type": "string", "init": "tmp", "persist": false],
            ],
            "exprs": [
                ["add", 0.1, 0.2],
                ["div", 9, 0],
                ["concat", ["const", 0], " ", ["fmtNum", 1234.567, 2]],
                ["relTime", Self.fixedNowMs - 180_000],
                ["sum", ["map", ["data", "items"], ["get", ["item"], "ms"]]],
                ["const", 1],
                ["const", 2],
                ["const", 3],
            ],
            "handlers": [
                [
                    ["inc", "count", 5, 6, 7],
                    ["openUrl", "javascript:alert(1)"],
                    ["request", "Deploy release"],
                ],
                [
                    ["openUrl", "https://comma.surf/status"],
                ],
            ],
            "nodes": [["type": "Text", "props": ["text": "ok"]]],
            "root": 0,
        ]
        let payload = try XCTUnwrap(CirPayloadDecoder.decode(raw: raw))
        let state = CirVM.initState(payload, savedState: ["count": .number(4), "secret": .string("ignored")])
        XCTAssertEqual(state["count"], .number(4))
        XCTAssertEqual(state["secret"], .string("tmp"), "Non-persistable slot must ignore saved state")

        let env = CirEnv(size: .chat, nowMs: Self.fixedNowMs, state: state)
        XCTAssertEqual(CirVM.evalExpr(payload, expr: .index(0), env: env).value, .number(0.3))
        XCTAssertEqual(CirVM.evalExpr(payload, expr: .index(1), env: env).value, .number(0))
        XCTAssertEqual(CirVM.evalExpr(payload, expr: .index(2), env: env).value, .string("USD 1234.57"))
        XCTAssertEqual(CirVM.evalExpr(payload, expr: .index(3), env: env).value, .string("3m ago"))
        XCTAssertEqual(CirVM.evalExpr(payload, expr: .index(4), env: env).value, .number(69))

        // Fuel exhaustion safely returns exhausted: true, value: .null
        let exhausted = CirVM.evalExpr(payload, expr: .index(4), env: env, maxFuel: 3)
        XCTAssertTrue(exhausted.exhausted)
        XCTAssertEqual(exhausted.value, .null)

        // Handler execution blocks unsafe openUrl while allowing request & bounded inc
        let h0 = CirVM.runHandler(payload, handlerIndex: 0, env: env)
        XCTAssertTrue(h0.stateChanged)
        XCTAssertEqual(h0.nextState["count"], .number(7))
        XCTAssertNil(h0.openUrl, "Unsafe javascript: URL must be rejected")
        XCTAssertEqual(h0.request, "Deploy release")

        let h1 = CirVM.runHandler(payload, handlerIndex: 1, env: env)
        XCTAssertEqual(h1.openUrl, "https://comma.surf/status")

        let persisted = CirVM.persistableState(payload, state: h0.nextState)
        XCTAssertEqual(persisted["count"], .number(7))
        XCTAssertNil(persisted["secret"])
    }

    // MARK: - Legacy v5 Compatibility

    func testLegacyV5PayloadConvertsLosslesslyToCir() throws {
        let v5: [String: Any] = [
            "version": 5,
            "summary": "Build status",
            "state": ["tab": "overview", "expanded": true],
            "view": [
                "type": "surface",
                "title": "Release v2.4",
                "icon": "github",
                "source": "GitHub",
                "children": [
                    ["type": "metric", "label": "Pass rate", "value": "99.4", "unit": "%", "delta": ["value": "+0.6%", "direction": "up"]],
                    ["type": "text", "when": "expanded", "text": "Active tab: {tab}"],
                    ["type": "button", "label": "Toggle", "action": ["type": "toggle", "key": "expanded"]],
                ],
            ],
        ]
        let cir = try XCTUnwrap(CirPayloadDecoder.decode(raw: v5))
        XCTAssertEqual(cir.format, "cir/1")
        XCTAssertEqual(cir.title, "Release v2.4")
        XCTAssertTrue(CirSemanticDedup.isRedundantBrandSource(icon: "github", source: "GitHub"))
        XCTAssertTrue(CirSemanticDedup.isRedundantStatusBadge(badge: "Merged", icon: "git-merge", status: "done"))
        XCTAssertFalse(CirSemanticDedup.isRedundantStatusBadge(badge: "Urgent", icon: "git-merge", status: "done"))

        let env = CirEnv(size: .chat, nowMs: Self.fixedNowMs, state: CirVM.initState(cir))
        let toggleNode = try XCTUnwrap(cir.nodes.first { $0.type == .button })
        let toggleHandler = try XCTUnwrap(toggleNode.onPress)
        let toggled = CirVM.runHandler(cir, handlerIndex: toggleHandler, env: env)
        XCTAssertEqual(toggled.nextState["expanded"], .bool(false))
    }

    func testV5RefreshActionCompilesAndTriggersRefreshOutcome() throws {
        let v5: [String: Any] = [
            "version": 5,
            "summary": "GitHub starter",
            "view": [
                "type": "surface",
                "title": "GitHub",
                "children": [
                    ["type": "button", "label": "Update now", "action": ["refresh": true]],
                ],
            ],
        ]
        let cir = try XCTUnwrap(CirPayloadDecoder.decode(raw: v5))
        let btn = try XCTUnwrap(cir.nodes.first { $0.type == .button })
        let handlerIdx = try XCTUnwrap(btn.onPress)
        let env = CirEnv(size: .large, nowMs: Self.fixedNowMs, state: CirVM.initState(cir))
        let outcome = CirVM.runHandler(cir, handlerIndex: handlerIdx, env: env)
        XCTAssertTrue(outcome.refresh)
        XCTAssertFalse(outcome.stateChanged)
        XCTAssertNil(outcome.request)
    }

    func testLegacyV5FullProtocolAlignmentAndStatePersistenceAcrossReopen() throws {
        let v5: [String: Any] = [
            "version": 5,
            "summary": "V5 full protocol",
            "state": ["count": 2, "tab": "a"],
            "view": [
                "type": "surface",
                "title": "Escaped {{braces}} {count}",
                "children": [
                    ["type": "toggle", "bind": "flag", "label": "Enable canary"],
                    ["type": "progress", "label": "Ratio", "value": "{count * 10}", "max": 100],
                    ["type": "button", "label": "Multi-set", "action": ["set": ["count": 5, "flag": true]]],
                    ["type": "button", "label": "Ask", "action": ["request": "Summary:\n{$state}"]],
                    ["type": "tabs", "bind": "tab", "items": [
                        ["id": "a", "label": "A", "body": [["type": "text", "text": "Tab A"]]],
                    ]],
                    ["type": "collapse", "title": "More", "body": [["type": "link", "title": "Docs", "url": "https://comma.surf/docs"]]],
                    ["type": "svg", "viewBox": "0 0 24 24", "shapes": [
                        ["type": "line", "x1": 0, "y1": 0, "x2": 24, "y2": 24, "dash": true],
                    ]],
                ],
            ],
        ]
        let cir = try XCTUnwrap(CirPayloadDecoder.decode(raw: v5))
        // collectV5StateKeys must discover `flag` from Toggle bind with `.any` slot so reopen preserves bool
        XCTAssertEqual(cir.state["flag"]?.type, .any)
        let reopenedState = CirVM.initState(cir, savedState: ["flag": .bool(true), "count": .number(5)])
        XCTAssertEqual(reopenedState["flag"], .bool(true))
        XCTAssertEqual(reopenedState["count"], .number(5))

        // Escaped braces + template evaluation
        let env = CirEnv(size: .chat, nowMs: Self.fixedNowMs, state: reopenedState)
        let rootTitle = cir.nodes[cir.root].props["title"].map { CirVM.toStr(evalProp(cir, prop: $0, env: env)) }
        XCTAssertEqual(rootTitle, "Escaped {braces} 5")

        // compileNumeric on Progress value
        let progNode = try XCTUnwrap(cir.nodes.first { $0.type == .progress })
        let progVal: CirValue? = progNode.props["value"].map { evalProp(cir, prop: $0, env: env) }
        XCTAssertEqual(progVal, .number(50))

        // Undiscriminated multi-key set & {$state} request
        let buttons = cir.nodes.filter { $0.type == .button }
        XCTAssertEqual(buttons.count, 2)
        let setRes = CirVM.runHandler(cir, handlerIndex: try XCTUnwrap(buttons[0].onPress), env: CirEnv(size: .chat, nowMs: Self.fixedNowMs, state: CirVM.initState(cir)))
        XCTAssertEqual(setRes.nextState["count"], .number(5))
        XCTAssertEqual(setRes.nextState["flag"], .bool(true))

        let reqRes = CirVM.runHandler(cir, handlerIndex: try XCTUnwrap(buttons[1].onPress), env: env)
        XCTAssertTrue(reqRes.request?.contains("flag: true") == true)
        XCTAssertTrue(reqRes.request?.contains("count: 5") == true)

        // tabs.items[].body & collapse.body & link -> LinkCard
        XCTAssertTrue(cir.nodes.contains { $0.type == .tab && !$0.children.isEmpty })
        XCTAssertTrue(cir.nodes.contains { $0.type == .linkCard })

        // SVG default stroke: "neutral" & dash: true -> strokeDasharray "4 3"
        let svgNode = try XCTUnwrap(cir.nodes.first { $0.type == .svg })
        let firstShape = try XCTUnwrap(svgNode.props["shapes"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(firstShape["stroke"]?.stringValue, "neutral")
        XCTAssertEqual(firstShape["strokeDasharray"]?.stringValue, "4 3")
    }

    func testMultiSeriesBarChartAndListItemsWithWhenAndPeopleRenderCleanly() throws {
        let raw: [String: Any] = [
            "version": 6, "format": "cir/1", "summary": "Bar & List",
            "consts": [], "data": [:], "state": ["showDone": ["type": "boolean", "init": false, "persist": false]],
            "exprs": [["state", "showDone"]],
            "handlers": [],
            "nodes": [
                ["type": "Surface", "props": ["title": "Team Activity", "people": ["Lin", "Alex"]], "children": [1, 2]],
                [
                    "type": "Chart",
                    "props": [
                        "chart": "bar",
                        "title": "Throughput",
                        "labels": ["Mon", "Tue", "Wed"],
                        "series": [
                            ["label": "API", "values": [12, 18, 15], "tone": "brand"],
                            ["label": "Worker", "values": [8, 11, 14], "tone": "success"],
                        ],
                    ],
                ],
                [
                    "type": "List",
                    "props": [
                        "marker": "number",
                        "items": [
                            ["when": 0, "title": "Hidden item", "lead": "00"],
                            ["title": "Visible item", "lead": "01", "at": "10:00", "people": ["Lin", ["name": "Sam"]], "meta": "ok"],
                        ],
                    ],
                ],
            ],
            "root": 0,
        ]
        let payload = try XCTUnwrap(CirPayloadDecoder.decode(raw: raw))
        let img = renderView(CirCardView(payload: payload, size: .large, nowOverrideMs: Self.fixedNowMs), width: 361, style: .light)
        XCTAssertGreaterThan(img.size.height, 120)
    }

    // MARK: - SwiftUI Native Rendering & Light/Dark Evidence Snapshots

    func testRendersCirCardsInLightAndDarkAcrossSizes() throws {
        let payload = try XCTUnwrap(CirPayloadDecoder.decode(raw: Self.richShowcasePayload()))
        let shotDir = ProcessInfo.processInfo.environment["COMMA_CIR_SHOT_DIR"]

        let cases: [(name: String, size: CirSize, width: CGFloat)] = [
            ("cir-chat-inline", .chat, 361),
            ("cir-tile-small", .small, 174),
            ("cir-tile-medium", .medium, 361),
            ("cir-tile-large", .large, 361),
        ]

        for (schemeName, style) in [("light", UIUserInterfaceStyle.light), ("dark", UIUserInterfaceStyle.dark)] {
            for item in cases {
                let view = CirCardView(
                    payload: payload,
                    size: item.size,
                    nowOverrideMs: Self.fixedNowMs
                )
                .padding(12)
                .frame(width: item.width + 24)
                .background(style == .dark ? Color(hex: 0x0F0F10) : Color(hex: 0xF5F5F5))

                let image = renderView(view, width: item.width + 24, style: style)
                XCTAssertGreaterThan(image.size.width, 100)
                XCTAssertGreaterThan(image.size.height, 60)

                if let shotDir, !shotDir.isEmpty {
                    let url = URL(fileURLWithPath: shotDir)
                        .appendingPathComponent("\(item.name)-\(schemeName).png")
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    let png = try XCTUnwrap(image.pngData())
                    try png.write(to: url)
                }
            }
        }
    }

    private func renderView<V: View>(_ view: V, width: CGFloat, style: UIUserInterfaceStyle) -> UIImage {
        let host = UIHostingController(rootView: view)
        host.safeAreaRegions = []
        host.overrideUserInterfaceStyle = style
        let measured = host.sizeThatFits(in: CGSize(width: width, height: 1400))
        let targetSize = CGSize(width: width, height: max(80, ceil(measured.height)))
        host.view.frame = CGRect(origin: .zero, size: targetSize)
        host.view.backgroundColor = .clear
        let window = UIWindow(frame: CGRect(origin: .zero, size: targetSize))
        window.overrideUserInterfaceStyle = style
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let image = renderer.image { _ in
            host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
        }
        window.isHidden = true
        window.rootViewController = nil
        return image
    }

    private static func richShowcasePayload() -> [String: Any] {
        [
            "version": 6,
            "format": "cir/1",
            "summary": "Production latency & deploy summary",
            "title": "API Health",
            "icon": "github",
            "source": "GitHub",
            "observedAt": "2026-12-28T23:15:00Z",
            "consts": [],
            "data": [:],
            "state": [
                "tab": ["type": "string", "init": "metrics", "persist": true],
            ],
            "exprs": [],
            "handlers": [
                [["request", "Investigate p99 latency spike"]],
                [["copy", "p99=142ms"]],
            ],
            "nodes": [
                // 0: Root Surface
                [
                    "type": "Surface",
                    "props": [
                        "title": "API Health",
                        "subtitle": "us-west1 production cluster",
                        "icon": "github",
                        "badge": "Healthy",
                        "tone": "success",
                        "people": [
                            ["name": "Lin Chen"],
                            ["name": "Alex Rivera"],
                            ["name": "Sam Park"],
                        ],
                    ],
                    "children": [1],
                ],
                // 1: Match by size
                [
                    "type": "Match",
                    "cases": [
                        "small": [2, 3],
                        "medium": [4, 5],
                        "large": [4, 5, 6, 7],
                        "chat": [4, 5, 8, 9],
                        "default": [4, 5, 8, 9],
                    ],
                ],
                // 2: Small metric
                [
                    "type": "Metric",
                    "props": [
                        "label": "p99 Latency",
                        "value": 142,
                        "unit": "ms",
                        "delta": ["value": "-12%", "direction": "down", "good": true],
                    ],
                ],
                // 3: Small sparkline
                [
                    "type": "Chart",
                    "props": [
                        "chart": "line",
                        "labels": ["12h", "14h", "16h", "18h", "20h", "22h"],
                        "values": [168, 161, 155, 149, 146, 142],
                        "tone": "success",
                    ],
                ],
                // 4: 2-col Metric Grid
                [
                    "type": "Grid",
                    "props": ["cols": 2, "gap": "sm"],
                    "children": [10, 11],
                ],
                // 5: Sparkline Chart
                [
                    "type": "Chart",
                    "props": [
                        "chart": "line",
                        "title": "Latency (6h)",
                        "unit": "ms",
                        "labels": ["13:00", "14:00", "15:00", "16:00", "17:00", "18:00"],
                        "values": [168, 161, 155, 149, 146, 142],
                        "tone": "brand",
                    ],
                ],
                // 6: Progress bar
                [
                    "type": "Progress",
                    "props": [
                        "label": "Rollout",
                        "value": 78,
                        "max": 100,
                        "valueText": "78%",
                        "tone": "success",
                    ],
                ],
                // 7: Service List
                [
                    "type": "List",
                    "children": [12, 13],
                ],
                // 8: Tabs
                [
                    "type": "Tabs",
                    "props": ["bind": "tab"],
                    "children": [14, 15],
                ],
                // 9: Action Row
                [
                    "type": "Row",
                    "props": ["gap": "sm"],
                    "children": [16, 17],
                ],
                // 10: Inset Metric 1
                ["type": "Inset", "children": [2]],
                // 11: Inset Metric 2
                [
                    "type": "Inset",
                    "children": [18],
                ],
                // 12: List Item 1
                [
                    "type": "Item",
                    "props": [
                        "title": "gateway-edge",
                        "detail": "18 pods ready",
                        "meta": "99.98%",
                        "status": "done",
                        "badge": "Done",
                    ],
                ],
                // 13: List Item 2
                [
                    "type": "Item",
                    "props": [
                        "title": "worker-queue",
                        "detail": "3 jobs pending",
                        "meta": "42 ms",
                        "status": "waiting",
                        "badge": "Canary",
                        "tone": "warning",
                    ],
                ],
                // 14: Tab 1 (Services & Table)
                [
                    "type": "Tab",
                    "props": ["id": "metrics", "label": "Services", "badge": "2"],
                    "children": [7, 19],
                ],
                // 15: Tab 2 (Gauge)
                [
                    "type": "Tab",
                    "props": ["id": "capacity", "label": "Capacity"],
                    "children": [20],
                ],
                // 16: Primary Action Button
                [
                    "type": "Button",
                    "props": ["label": "Inspect spike", "variant": "primary"],
                    "onPress": 0,
                ],
                // 17: Secondary Action Button
                [
                    "type": "Button",
                    "props": ["label": "Copy p99", "variant": "secondary"],
                    "onPress": 1,
                ],
                // 18: Metric 2
                [
                    "type": "Metric",
                    "props": [
                        "label": "Error Rate",
                        "value": 0.04,
                        "unit": "%",
                        "delta": ["value": "+0.01%", "direction": "up", "good": false],
                    ],
                ],
                // 19: Table with compact auto-pagination
                [
                    "type": "Table",
                    "props": [
                        "columns": ["Region", "p99", "Status"],
                        "align": ["left", "right", "right"],
                        "rows": [
                            ["us-west1", "142 ms", ["text": "OK", "tone": "success"]],
                            ["eu-west1", "158 ms", ["text": "OK", "tone": "success"]],
                            ["ap-east1", "184 ms", ["text": "Warm", "tone": "warning"]],
                        ],
                    ],
                ],
                // 20: Gauge
                [
                    "type": "Gauge",
                    "props": [
                        "value": 64,
                        "min": 0,
                        "max": 100,
                        "valueText": "64%",
                        "label": "CPU",
                        "style": "arc",
                        "tone": "brand",
                    ],
                ],
            ],
            "root": 0,
        ]
    }

    // MARK: - LeadRail True CoreText Metrics, Scope Isolation, Runtime Collapse & Bar Rendering

    func testLeadRailTrueFontMetricsDynamicTypeScopeIsolationAndBarCardHost() throws {
        // 1. CoreText real font measurement: Emoji ZWJ stays compact (1 glyph), CJK & Dynamic Type scale naturally.
        let standardFont = CirLeadRail.captionTabularFont(compatibleWith: UITraitCollection(preferredContentSizeCategory: .large))
        let accessibilityFont = CirLeadRail.captionTabularFont(compatibleWith: UITraitCollection(preferredContentSizeCategory: .accessibilityExtraLarge))
        let zwjW = CirLeadRail.measureText("👨‍👩‍👧‍👦", font: standardFont)
        let cjkW = CirLeadRail.measureText("上午十点", font: standardFont)
        let timeW = CirLeadRail.measureText("09:00–10:30", font: standardFont)
        let bigTimeW = CirLeadRail.measureText("09:00–10:30", font: accessibilityFont)
        XCTAssertLessThan(zwjW, 30, "Emoji ZWJ must measure as a single grapheme, not 7 code points")
        XCTAssertGreaterThan(cjkW, 30, "4 CJK glyphs must measure wider than 30pt")
        XCTAssertGreaterThan(bigTimeW, timeW + 10, "Dynamic Type must scale captionTabularFont width")

        // Tabular digits: "11:11" and "88:88" must match in monospaced-digit caption font.
        let onesW = CirLeadRail.measureText("11:11", font: standardFont)
        let eightsW = CirLeadRail.measureText("88:88", font: standardFont)
        XCTAssertEqual(onesW, eightsW, accuracy: 0.5, "Tabular digits must produce identical width")

        // 2. Scope isolation (Grid), runtime Collapse, Tabs, and Small 3-row cap + spanStart.
        let raw: [String: Any] = [
            "version": 6,
            "format": "cir/1",
            "summary": "LeadRail Scope",
            "clock": "none",
            "consts": [],
            "data": [:],
            "state": [:],
            "exprs": [],
            "handlers": [],
            "nodes": [
                ["type": "Surface", "props": ["title": "Schedule"], "children": [1, 2, 3]],
                [
                    "type": "List",
                    "props": [
                        "marker": "bar",
                        "items": [
                            ["lead": "09:00–10:30", "title": "Row 1", "subtitle": "First line\nSecond line\nThird line"],
                            ["lead": "10:45–11:00", "title": "Row 2"],
                            ["lead": "11:15–12:00", "title": "Row 3"],
                            ["lead": "Very long fourth row lead", "title": "Row 4"],
                        ],
                    ],
                ],
                ["type": "Grid", "props": ["cols": 2], "children": [4, 5]],
                ["type": "Collapse", "props": ["title": "More", "open": false], "children": [6]],
                ["type": "List", "props": ["marker": "bar", "items": [["lead": "10:00", "title": "Left"]]]],
                ["type": "List", "props": ["marker": "bar", "items": [["lead": "After meeting extremely long", "title": "Right"]]]],
                ["type": "List", "props": ["marker": "bar", "items": [["lead": "After meeting", "title": "Collapsed item"]]]],
            ],
            "root": 0,
        ]
        let payload = try XCTUnwrap(CirPayloadDecoder.decode(raw: raw))
        let chatEnv = CirEnv(size: .chat, nowMs: Self.fixedNowMs, state: [:])

        // Grid does NOT leak into outer scope; closed Collapse is skipped.
        let closedW = CirLeadRail.scopeWidth(
            payload: payload,
            rootIndex: 0,
            rootPath: "r",
            env: chatEnv,
            localCollapse: [:],
            room: 360,
            includeSelf: false,
            font: standardFont
        )
        // Opening Collapse at path "r.c2" includes "After meeting" (and still excludes Grid).
        let openW = CirLeadRail.scopeWidth(
            payload: payload,
            rootIndex: 0,
            rootPath: "r",
            env: chatEnv,
            localCollapse: ["r.c2": true],
            room: 360,
            includeSelf: false,
            font: standardFont
        )
        XCTAssertGreaterThanOrEqual(openW, closedW)
        XCTAssertLessThanOrEqual(openW, 96)

        // Grid left column isolates from outer wide lead and stays compact at minLead (40pt).
        let gridLeftW = CirLeadRail.scopeWidth(
            payload: payload,
            rootIndex: 4,
            rootPath: "r.c1.g0",
            env: chatEnv,
            localCollapse: [:],
            room: 176,
            includeSelf: true,
            font: standardFont
        )
        XCTAssertEqual(gridLeftW, CirLeadRail.minLead, "Narrow Grid left column with '10:00' must stay at 40pt floor")

        // Grid right column caps to 32% of 176pt = 56pt.
        let gridRightW = CirLeadRail.scopeWidth(
            payload: payload,
            rootIndex: 5,
            rootPath: "r.c1.g1",
            env: chatEnv,
            localCollapse: [:],
            room: 176,
            includeSelf: true,
            font: standardFont
        )
        XCTAssertEqual(gridRightW, floor(176 * 0.32), "Grid right column must cap to floor(room * 0.32)")

        // Small size caps scan to 3 rows and applies spanStart ("09:00–10:30" -> "09:00"), ignoring 4th row's long lead.
        let smallEnv = CirEnv(size: .small, nowMs: Self.fixedNowMs, state: [:])
        let smallW = CirLeadRail.scopeWidth(
            payload: payload,
            rootIndex: 0,
            rootPath: "r",
            env: smallEnv,
            localCollapse: [:],
            room: 146,
            includeSelf: false,
            font: standardFont
        )
        XCTAssertEqual(smallW, CirLeadRail.minLead, "Small 3-row scan with spanStart must stay at 40pt and ignore 4th row")

        // 3. Host CirCardView with marker="bar" and multi-line rows to verify layout/rendering succeeds without crash.
        let host = UIHostingController(rootView: CirCardView(payload: payload, size: .chat, nowOverrideMs: Self.fixedNowMs))
        let fitted = host.sizeThatFits(in: CGSize(width: 360, height: UIView.layoutFittingExpandedSize.height))
        XCTAssertGreaterThan(fitted.width, 0)
        XCTAssertGreaterThan(fitted.height, 80)

        // 4. P1-9: Bold Text legibility weight uses distinct cache key and measures wider than regular.
        let boldFont = CirLeadRail.captionTabularFont(
            compatibleWith: UITraitCollection(traitsFrom: [
                UITraitCollection(preferredContentSizeCategory: .large),
                UITraitCollection(legibilityWeight: .bold),
            ])
        )
        let regW = CirLeadRail.measureText("After meeting", font: standardFont)
        let boldW = CirLeadRail.measureText("After meeting", font: boldFont)
        XCTAssertGreaterThanOrEqual(boldW, regW)

        // 5. P1-7 + P2-1: Tabs with when=false first Tab preserves original child index (t1) for nested Collapse,
        // and standalone Item contributes its lead to the enclosing scope.
        let hiddenTabRaw: [String: Any] = [
            "version": 6, "format": "cir/1", "summary": "HiddenTab",
            "consts": [], "data": [:], "state": [:], "exprs": [["lit", false]], "handlers": [],
            "nodes": [
                ["type": "Surface", "props": ["title": "Hidden Tab"], "children": [1, 7]],
                ["type": "Tabs", "props": ["id": "ht"], "children": [2, 3]],
                ["type": "Tab", "when": 0, "props": ["id": "h", "label": "Hidden"], "children": [4]],
                ["type": "Tab", "props": ["id": "v", "label": "Visible"], "children": [5]],
                ["type": "List", "props": ["items": [["lead": "Hidden very wide lead", "title": "H"]]]],
                ["type": "Collapse", "props": ["title": "Extra", "open": false], "children": [6]],
                ["type": "List", "props": ["items": [["lead": "After meeting", "title": "Inside"]]]],
                ["type": "Item", "props": ["lead": "09:00", "title": "Standalone item"]],
            ],
            "root": 0,
        ]
        let htPayload = try XCTUnwrap(CirPayloadDecoder.decode(raw: hiddenTabRaw))
        let htClosed = CirLeadRail.scopeWidth(
            payload: htPayload, rootIndex: 0, rootPath: "r", env: chatEnv,
            localCollapse: [:], room: 360, includeSelf: false, font: standardFont
        )
        let htOpen = CirLeadRail.scopeWidth(
            payload: htPayload, rootIndex: 0, rootPath: "r", env: chatEnv,
            localCollapse: ["r.c0.t1.c0": true], room: 360, includeSelf: false, font: standardFont
        )
        XCTAssertEqual(htClosed, CirLeadRail.minLead, "Hidden Tab must be skipped; standalone 09:00 Item gives 40pt floor")
        XCTAssertGreaterThan(htOpen, htClosed, "Opening Collapse at original tab index r.c0.t1.c0 widens rail")

        // 6. P1-R2-3: Large Tile with marker="bar" must keep finite natural height (never expand to 1400pt).
        let barTileRaw: [String: Any] = [
            "version": 6, "format": "cir/1", "summary": "BarTile",
            "consts": [], "data": [:], "state": [:], "exprs": [], "handlers": [],
            "nodes": [
                ["type": "Surface", "props": ["title": "Weekday plan"], "children": [1]],
                [
                    "type": "List",
                    "props": [
                        "marker": "bar",
                        "items": [
                            ["lead": "09:00", "title": "Stand-up", "subtitle": "15m"],
                            ["lead": "11:00", "title": "Design review", "subtitle": "60m"],
                        ],
                    ],
                ],
            ],
            "root": 0,
        ]
        let barTilePayload = try XCTUnwrap(CirPayloadDecoder.decode(raw: barTileRaw))
        let tileHost = UIHostingController(rootView: CirCardView(payload: barTilePayload, size: .large, nowOverrideMs: Self.fixedNowMs))
        let tileFitted = tileHost.sizeThatFits(in: CGSize(width: 361, height: 1400))
        XCTAssertGreaterThan(tileFitted.height, 60)
        XCTAssertLessThan(tileFitted.height, 260, "marker=bar in Large Tile must not expand row height to 1400pt (got \(tileFitted.height))")
    }

    // MARK: - Metric Real-Width Uniform Grid Autoshrink & Narrow Column Folding

    func testMetricGridAutoshrinkUniformFontAndNarrowColumnFolding() throws {
        func makeMetricGridPayload(cols: Int, metrics: [(label: String, value: String, unit: String?)], wrappedInInset: Bool = false) throws -> CirPayload {
            var nodes: [[String: Any]] = []
            // 0: Surface, 1: Grid
            var gridChildren: [Int] = []
            nodes.append(["type": "Surface", "props": ["title": "Daily Metrics"], "children": [1]])
            nodes.append(["type": "Grid", "props": ["cols": cols, "gap": "sm"], "children": []])
            for m in metrics {
                var props: [String: Any] = ["label": m.label, "value": m.value]
                if let u = m.unit { props["unit"] = u }
                let metricIdx = nodes.count
                nodes.append(["type": "Metric", "props": props])
                if wrappedInInset {
                    let insetIdx = nodes.count
                    nodes.append(["type": "Inset", "props": ["gap": "sm"], "children": [metricIdx]])
                    gridChildren.append(insetIdx)
                } else {
                    gridChildren.append(metricIdx)
                }
            }
            nodes[1]["children"] = gridChildren
            let raw: [String: Any] = [
                "version": 6, "format": "cir/1", "summary": "Metric Grid Stress",
                "consts": [], "data": [:], "state": [:], "exprs": [], "handlers": [],
                "nodes": nodes, "root": 0,
            ]
            return try XCTUnwrap(CirPayloadDecoder.decode(raw: raw))
        }

        let envMedium = CirEnv(size: .medium, nowMs: Self.fixedNowMs, state: [:])
        let envLarge = CirEnv(size: .large, nowMs: Self.fixedNowMs, state: [:])
        let gap: CGFloat = 6 // "sm"

        // 1. 3-col narrow card (295pt & 310pt outer -> content ~267pt / 282pt) with 12,580 / $2,280 / -$48,920
        let threeColPayload = try makeMetricGridPayload(cols: 3, metrics: [
            ("Orders", "12,580", nil),
            ("Revenue", "$2,280", nil),
            ("Delta", "-$48,920", nil),
        ])
        for cardW in [CGFloat(295), CGFloat(310)] {
            let contentRoom = cardW - 28 // Medium Surface pad 14 * 2
            let plan = CirMetricLayout.planGrid(
                payload: threeColPayload,
                gridNode: threeColPayload.nodes[1],
                env: envMedium,
                outerRoom: contentRoom,
                gap: gap
            )
            let fontSize = try XCTUnwrap(plan.sharedFontSize)
            XCTAssertTrue(CirMetricLayout.fontSteps.contains(fontSize), "Shared font size must come from token ladder")
            XCTAssertGreaterThanOrEqual(fontSize, CirMetricLayout.minFontSize)
            XCTAssertTrue(plan.fitsAll, "3-col metrics at \(cardW)pt must fit cleanly without overflow")
            for val in ["12,580", "$2,280", "-$48,920"] {
                let measured = CirMetricLayout.measureValue(val, fontSize: fontSize)
                XCTAssertLessThanOrEqual(measured, plan.colRoom - CirMetricLayout.safetyMargin, "\(val) at \(fontSize)pt must fit colRoom \(plan.colRoom)")
            }
        }

        // 2. 4-col with long currency $123,456.78 and $1,234,567 across width sweep 240..420pt
        let fourColMetrics: [(label: String, value: String, unit: String?)] = [
            ("Volume", "12,580", "ops"),
            ("Avg", "$2,280", nil),
            ("Gross", "$123,456.78", nil),
            ("Annual", "$1,234,567", "USD"),
        ]
        let fourColLongPayload = try makeMetricGridPayload(cols: 4, metrics: fourColMetrics)
        for cardW in stride(from: CGFloat(240), through: CGFloat(420), by: 15) {
            let contentRoom = cardW - 28
            let plan = CirMetricLayout.planGrid(
                payload: fourColLongPayload,
                gridNode: fourColLongPayload.nodes[1],
                env: envLarge,
                outerRoom: contentRoom,
                gap: gap
            )
            let fontSize = try XCTUnwrap(plan.sharedFontSize)
            XCTAssertTrue(CirMetricLayout.fontSteps.contains(fontSize) || fontSize >= CirMetricLayout.emergencyMinFontSize)
            XCTAssertTrue(plan.effectiveCols == 1 || plan.effectiveCols == 2 || plan.effectiveCols == 4)
            if cardW <= 295 {
                XCTAssertEqual(plan.effectiveCols, 2, "4-col long currency at \(cardW)pt must auto-fold to 2 cols")
            }
            for item in fourColMetrics {
                var measured = CirMetricLayout.measureValue(item.value, fontSize: fontSize)
                if !plan.hideInlineUnit, let unit = item.unit {
                    measured += CirMetricLayout.unitSpacing + CirMetricLayout.measureUnit(unit)
                }
                XCTAssertLessThanOrEqual(measured, plan.colRoom - CirMetricLayout.safetyMargin, "\(item.value) (unit=\(item.unit ?? "nil"), hide=\(plan.hideInlineUnit)) must not overflow colRoom \(plan.colRoom) at cardW=\(cardW)")
            }
        }

        // 2b. Inline unit hiding stage (fits without dropping columns once long unit is hidden)
        let unitHidePayload = try makeMetricGridPayload(cols: 3, metrics: [
            ("A", "12,580", "units/mo"),
            ("B", "$2,280", "USD/mo"),
            ("C", "9,410", "req/sec"),
        ])
        let unitHidePlan = CirMetricLayout.planGrid(
            payload: unitHidePayload,
            gridNode: unitHidePayload.nodes[1],
            env: envMedium,
            outerRoom: 220,
            gap: gap
        )
        XCTAssertTrue(unitHidePlan.hideInlineUnit, "Long inline units in narrow 3-col Grid must hide inline unit to preserve full digits")
        XCTAssertTrue(unitHidePlan.fitsAll)

        // 2c. Mixed Grid (Metric + Text) folds to 2 cols when narrow; extreme long currency folds to 1 col + proportional shrink
        let mixedRaw: [String: Any] = [
            "version": 6, "format": "cir/1", "summary": "Mixed Grid",
            "consts": [], "data": [:], "state": [:], "exprs": [], "handlers": [],
            "nodes": [
                ["type": "Grid", "props": ["cols": 4, "gap": "sm"], "children": [1, 2, 3, 4]],
                ["type": "Metric", "props": ["label": "Gross", "value": "$123,456.78"]],
                ["type": "Metric", "props": ["label": "Net", "value": "$1,234,567"]],
                ["type": "Text", "props": ["text": "Updated"]],
                ["type": "Metric", "props": ["label": "Avg", "value": "$2,280"]],
            ],
            "root": 0,
        ]
        let mixedPayload = try XCTUnwrap(CirPayloadDecoder.decode(raw: mixedRaw))
        let mixedPlan = CirMetricLayout.planGrid(payload: mixedPayload, gridNode: mixedPayload.nodes[0], env: envMedium, outerRoom: 240, gap: gap)
        XCTAssertFalse(mixedPlan.isPureMetricGrid)
        XCTAssertEqual(mixedPlan.effectiveCols, 2, "Mixed Grid with overflowing Metrics must also fold to 2 cols")
        XCTAssertTrue(mixedPlan.fitsAll)

        let extremePayload = try makeMetricGridPayload(cols: 3, metrics: [
            ("Extreme", "-$123,456,789,012.34", "USD"),
            ("Short", "980", nil),
            ("Mid", "$2,280", nil),
        ])
        let extremePlan = CirMetricLayout.planGrid(payload: extremePayload, gridNode: extremePayload.nodes[1], env: envMedium, outerRoom: 150, gap: gap)
        let extremeFont = try XCTUnwrap(extremePlan.sharedFontSize)
        XCTAssertEqual(extremePlan.effectiveCols, 1, "Extreme long currency at 150pt must fold down to 1 col")
        XCTAssertGreaterThanOrEqual(extremeFont, CirMetricLayout.emergencyMinFontSize)
        XCTAssertLessThanOrEqual(CirMetricLayout.measureValue("-$123,456,789,012.34", fontSize: extremeFont), extremePlan.colRoom - CirMetricLayout.safetyMargin)

        // 2d. Row sibling Metric shared font size + bold legibility trait cache
        let rowRaw: [String: Any] = [
            "version": 6, "format": "cir/1", "summary": "Row Sibling Metrics",
            "consts": [], "data": [:], "state": [:], "exprs": [], "handlers": [],
            "nodes": [
                ["type": "Row", "props": ["gap": "sm", "justify": "between"], "children": [1, 2]],
                ["type": "Metric", "props": ["label": "Count", "value": "980"]],
                ["type": "Metric", "props": ["label": "Total", "value": "$1,234,567.89", "delta": ["value": "+12.4%", "direction": "up"]]],
            ],
            "root": 0,
        ]
        let rowPayload = try XCTUnwrap(CirPayloadDecoder.decode(raw: rowRaw))
        let rowPlan = try XCTUnwrap(CirMetricLayout.planRow(payload: rowPayload, rowNode: rowPayload.nodes[0], env: envMedium, childRoom: 120))
        XCTAssertLessThanOrEqual(rowPlan.fontSize, 24, "Row sibling Metrics must share font size capped at 24pt")
        XCTAssertTrue(rowPlan.fitsAll)
        let regularTraits = UITraitCollection(legibilityWeight: .regular)
        let boldTraits = UITraitCollection(legibilityWeight: .bold)
        XCTAssertGreaterThanOrEqual(
            CirMetricLayout.measureValue("$123,456.78", fontSize: 18, traits: boldTraits),
            CirMetricLayout.measureValue("$123,456.78", fontSize: 18, traits: regularTraits)
        )

        // 3. Penetrate Inset / Stack / active Match, and stop at nested Grid / Row / Tabs
        let nestedRaw: [String: Any] = [
            "version": 6, "format": "cir/1", "summary": "Nested Metric Collection",
            "consts": [], "data": [:], "state": [:], "exprs": [], "handlers": [],
            "nodes": [
                ["type": "Grid", "props": ["cols": 3, "gap": "sm"], "children": [1, 2, 3]],
                ["type": "Inset", "props": [:], "children": [4]],
                ["type": "Stack", "props": [:], "children": [5]],
                ["type": "Match", "cases": ["medium": [6], "large": [7]]],
                ["type": "Metric", "props": ["label": "A", "value": "12,580"]],
                ["type": "Metric", "props": ["label": "B", "value": "$123,456.78"]],
                ["type": "Metric", "props": ["label": "C", "value": "-$9,840", "unit": "USD"]],
                ["type": "Metric", "props": ["label": "C-Large", "value": "999,999,999,999"]],
            ],
            "root": 0,
        ]
        let nestedPayload = try XCTUnwrap(CirPayloadDecoder.decode(raw: nestedRaw))
        let collected = CirMetricLayout.collectGridMetrics(payload: nestedPayload, gridNode: nestedPayload.nodes[0], env: envMedium)
        XCTAssertEqual(collected.metrics.count, 3, "Must collect Metrics through Inset, Stack, and active Match only")
        XCTAssertTrue(collected.isPureMetricGrid)
        XCTAssertEqual(collected.metrics[0].insetPadding, CirMetricLayout.insetHorizontalPadding)
        XCTAssertEqual(collected.metrics[2].value, "-$9,840", "Active Medium Match branch must be collected, not Large")

        // Nested Row stops collection and marks grid non-pure
        let stopRaw: [String: Any] = [
            "version": 6, "format": "cir/1", "summary": "Stop Boundary",
            "consts": [], "data": [:], "state": [:], "exprs": [], "handlers": [],
            "nodes": [
                ["type": "Grid", "props": ["cols": 3, "gap": "sm"], "children": [1, 2]],
                ["type": "Metric", "props": ["label": "A", "value": "$2,280"]],
                ["type": "Row", "props": [:], "children": [3]],
                ["type": "Metric", "props": ["label": "Inner", "value": "$999,999,999"]],
            ],
            "root": 0,
        ]
        let stopPayload = try XCTUnwrap(CirPayloadDecoder.decode(raw: stopRaw))
        let stopCollected = CirMetricLayout.collectGridMetrics(payload: stopPayload, gridNode: stopPayload.nodes[0], env: envMedium)
        XCTAssertEqual(stopCollected.metrics.count, 1, "Nested Row must stop Metric collection")
        XCTAssertFalse(stopCollected.isPureMetricGrid)

        // 4. SwiftUI host render with containerWidth (295pt / 310pt), delta, Match -> Surface, Stack center, Row end/between, Tabs/Collapse reset
        let complexHostRaw: [String: Any] = [
            "version": 6, "format": "cir/1", "summary": "Complex Host",
            "consts": [], "data": [:], "state": [:], "exprs": [], "handlers": [],
            "nodes": [
                ["type": "Match", "cases": ["medium": [1], "default": [1]]],
                ["type": "Surface", "props": ["title": "Metrics & Alignment"], "children": [2, 3, 4]],
                ["type": "Stack", "props": ["align": "center"], "children": [5]],
                ["type": "Row", "props": ["justify": "end", "gap": "sm"], "children": [6, 7]],
                ["type": "Collapse", "props": ["title": "More", "open": true], "children": [8]],
                ["type": "Metric", "props": ["label": "Centered", "value": "$123,456.78", "delta": ["value": "+14.2%", "direction": "up"]]],
                ["type": "Metric", "props": ["label": "Left", "value": "980"]],
                ["type": "Metric", "props": ["label": "Right", "value": "-$123,456,789,012.34"]],
                ["type": "Metric", "props": ["label": "Inside Collapse", "value": "42"]],
            ],
            "root": 0,
        ]
        let complexPayload = try XCTUnwrap(CirPayloadDecoder.decode(raw: complexHostRaw))
        for width in [CGFloat(295), CGFloat(310)] {
            let host1 = UIHostingController(rootView: CirCardView(payload: fourColLongPayload, size: .medium, nowOverrideMs: Self.fixedNowMs, containerWidth: width))
            let fitted1 = host1.sizeThatFits(in: CGSize(width: width, height: 600))
            XCTAssertGreaterThan(fitted1.height, 40)
            XCTAssertLessThanOrEqual(fitted1.width, width + 1, "CirCardView must not overflow containerWidth \(width)pt")

            let host2 = UIHostingController(rootView: CirCardView(payload: complexPayload, size: .medium, nowOverrideMs: Self.fixedNowMs, containerWidth: width))
            let fitted2 = host2.sizeThatFits(in: CGSize(width: width, height: 800))
            XCTAssertGreaterThan(fitted2.height, 60)
            XCTAssertLessThanOrEqual(fitted2.width, width + 1, "Complex Match->Surface/Row/Collapse card must not overflow \(width)pt")
        }

        // 5. iOS Row with wrap: true still shares divided childRoom & font size (HStack does not wrap)
        let wrapRowRaw: [String: Any] = [
            "version": 6, "format": "cir/1", "summary": "Wrap Row 3 Metrics",
            "consts": [], "data": [:], "state": [:], "exprs": [], "handlers": [],
            "nodes": [
                ["type": "Surface", "props": ["title": "Wrap Row"], "children": [1]],
                ["type": "Row", "props": ["wrap": true, "gap": "sm"], "children": [2, 3, 4]],
                ["type": "Metric", "props": ["label": "Q1", "value": "$1,234,567.89"]],
                ["type": "Metric", "props": ["label": "Q2", "value": "$1,234,567.89"]],
                ["type": "Metric", "props": ["label": "Q3", "value": "$1,234,567.89"]],
            ],
            "root": 0,
        ]
        let wrapRowPayload = try XCTUnwrap(CirPayloadDecoder.decode(raw: wrapRowRaw))
        let wrapRowChildRoom = floor((267.0 - 6.0 * 2.0) / 3.0)
        let wrapRowPlan = try XCTUnwrap(CirMetricLayout.planRow(payload: wrapRowPayload, rowNode: wrapRowPayload.nodes[1], env: envMedium, childRoom: wrapRowChildRoom))
        XCTAssertLessThanOrEqual(wrapRowPlan.fontSize, 12, "3 long values in 295pt wrap=true Row must shrink via divided childRoom")
        XCTAssertTrue(wrapRowPlan.fitsAll)
        let wrapHost = UIHostingController(rootView: CirCardView(payload: wrapRowPayload, size: .medium, nowOverrideMs: Self.fixedNowMs, containerWidth: 295))
        let wrapFitted = wrapHost.sizeThatFits(in: CGSize(width: 295, height: 600))
        XCTAssertLessThanOrEqual(wrapFitted.width, 296, "wrap=true Row with 3 long metrics must not overflow 295pt")
    }
}
