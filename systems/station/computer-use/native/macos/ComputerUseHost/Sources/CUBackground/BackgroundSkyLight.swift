import ApplicationServices
import CoreGraphics
import Darwin
import Foundation
import ObjectiveC

enum BackgroundSkyLight {
    private typealias PostToPidFn = @convention(c) (pid_t, CGEvent) -> Void
    private typealias SetAuthMessageFn = @convention(c) (CGEvent, AnyObject) -> Void
    private typealias SetIntFieldFn = @convention(c) (CGEvent, UInt32, Int64) -> Void
    private typealias SetWindowLocationFn = @convention(c) (CGEvent, CGPoint) -> Void
    private typealias FactoryMsgSendFn = @convention(c) (
        AnyObject,
        Selector,
        UnsafeMutableRawPointer,
        Int32,
        UInt32
    ) -> AnyObject?
    private typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Int32
    private typealias PostEventRecordToFn = @convention(c) (UnsafeRawPointer, UnsafePointer<UInt8>) -> Int32
    private typealias MainConnectionIDFn = @convention(c) () -> UInt32
    private typealias GetWindowOwnerFn = @convention(c) (UInt32, CGWindowID, UnsafeMutablePointer<UInt32>) -> Int32
    private typealias GetConnectionPSNFn = @convention(c) (UInt32, UnsafeMutableRawPointer) -> Int32
    private typealias AXUIElementGetWindowFn = @convention(c) (
        AXUIElement,
        UnsafeMutablePointer<CGWindowID>
    ) -> AXError

    private struct EventPost {
        let postToPid: PostToPidFn
        let setAuthMessage: SetAuthMessageFn?
        let msgSendFactory: FactoryMsgSendFn?
        let messageClass: AnyClass?
        let factorySelector: Selector
    }

    private static let eventPost: EventPost? = {
        loadSkyLight()
        guard let postToPid = symbol("SLEventPostToPid", as: PostToPidFn.self) else {
            return nil
        }

        return EventPost(
            postToPid: postToPid,
            setAuthMessage: symbol("SLEventSetAuthenticationMessage", as: SetAuthMessageFn.self),
            msgSendFactory: symbol("objc_msgSend", as: FactoryMsgSendFn.self),
            messageClass: NSClassFromString("SLSEventAuthenticationMessage"),
            factorySelector: NSSelectorFromString("messageWithEventRecord:pid:version:")
        )
    }()

    private static let setIntField = resolveSkyLight("SLEventSetIntegerValueField", as: SetIntFieldFn.self)
    private static let setWindowLocation = resolveSkyLight("CGEventSetWindowLocation", as: SetWindowLocationFn.self)
    private static let postEventRecordTo = resolveSkyLight("SLPSPostEventRecordTo", as: PostEventRecordToFn.self)
    private static let mainConnectionID = resolveSkyLight("CGSMainConnectionID", as: MainConnectionIDFn.self)
    private static let getWindowOwner = resolveSkyLight("SLSGetWindowOwner", as: GetWindowOwnerFn.self)
    private static let getConnectionPSN = resolveSkyLight("SLSGetConnectionPSN", as: GetConnectionPSNFn.self)
    private static let getProcessForPID = resolveHIServices("GetProcessForPID", as: GetProcessForPIDFn.self)
    private static let getWindowForAXElement = resolveHIServices(
        "_AXUIElementGetWindow",
        as: AXUIElementGetWindowFn.self
    )

    static var canPostEvents: Bool {
        eventPost != nil
    }

    @discardableResult
    static func postToPid(
        _ pid: pid_t,
        event: CGEvent,
        attachAuthMessage: Bool
    ) -> Bool {
        guard let eventPost else { return false }
        if attachAuthMessage,
           let setAuthMessage = eventPost.setAuthMessage,
           let msgSendFactory = eventPost.msgSendFactory,
           let messageClass = eventPost.messageClass,
           class_respondsToSelector(object_getClass(messageClass), eventPost.factorySelector),
           let record = extractEventRecord(from: event),
           let message = msgSendFactory(
               messageClass as AnyObject,
               eventPost.factorySelector,
               record,
               pid,
               0
           )
        {
            setAuthMessage(event, message)
        }
        eventPost.postToPid(pid, event)
        return true
    }

    @discardableResult
    static func setIntegerField(_ event: CGEvent, field: UInt32, value: Int64) -> Bool {
        guard let setIntField else { return false }
        setIntField(event, field, value)
        return true
    }

    @discardableResult
    static func setWindowLocalPoint(_ event: CGEvent, _ point: CGPoint) -> Bool {
        guard let setWindowLocation else { return false }
        setWindowLocation(event, point)
        return true
    }

    /// Builds the 0xF8-byte AppKit-defined activation/deactivation record for `windowID`.
    static func buildActivationRecord(windowID: CGWindowID, active: Bool) -> [UInt8] {
        var eventRecord = [UInt8](repeating: 0, count: 0xF8)
        eventRecord[0x04] = 0xF8
        eventRecord[0x08] = 0x0D
        let rawWindowID = UInt32(windowID)
        eventRecord[0x3C] = UInt8(rawWindowID & 0xFF)
        eventRecord[0x3D] = UInt8((rawWindowID >> 8) & 0xFF)
        eventRecord[0x3E] = UInt8((rawWindowID >> 16) & 0xFF)
        eventRecord[0x3F] = UInt8((rawWindowID >> 24) & 0xFF)
        eventRecord[0x8A] = active ? 0x01 : 0x02
        return eventRecord
    }

    /// Builds a 0xF8-byte make-key record (`kind: 0x01` or `0x02`) for `windowID`.
    static func buildMakeKeyRecord(windowID: CGWindowID, kind: UInt8) -> [UInt8] {
        var eventRecord = [UInt8](repeating: 0, count: 0xF8)
        eventRecord[0x04] = 0xF8
        eventRecord[0x08] = kind
        eventRecord[0x3A] = 0x10
        for index in 0x20 ..< 0x30 {
            eventRecord[index] = 0xFF
        }
        let rawWindowID = UInt32(windowID)
        eventRecord[0x3C] = UInt8(rawWindowID & 0xFF)
        eventRecord[0x3D] = UInt8((rawWindowID >> 8) & 0xFF)
        eventRecord[0x3E] = UInt8((rawWindowID >> 16) & 0xFF)
        eventRecord[0x3F] = UInt8((rawWindowID >> 24) & 0xFF)
        return eventRecord
    }

    /// Tells `targetPID` that `windowID` became active (`active == true`) or inactive
    /// (`active == false`) without raising it or stealing focus from the frontmost app.
    @discardableResult
    static func postActivation(targetPID: pid_t, windowID: CGWindowID, active: Bool) -> Bool {
        guard windowID != 0 else { return false }
        let record = buildActivationRecord(windowID: windowID, active: active)
        return postEventRecord(record, targetPID: targetPID, windowID: windowID)
    }

    /// Primes `targetPID`'s window (`windowID`) to accept background mouse/key events
    /// without raising it or defocusing the user's current foreground application.
    ///
    /// Posting `0x02` (defocus) to `_SLPSGetFrontProcess()` would immediately fire
    /// `applicationDidResignActive` on the user's active window and steal focus on
    /// every background click/drag; sending only `0x01` to `targetPSN` activates
    /// event delivery in the target process while leaving the user's foreground app active.
    @discardableResult
    static func focusWithoutRaise(targetPID: pid_t, windowID: CGWindowID) -> Bool {
        postActivation(targetPID: targetPID, windowID: windowID, active: true)
    }

    /// Makes `windowID` the key window inside `targetPID` without activating or raising it:
    /// posts the activation record, sleeps `postActivateDelayUs`, then posts make-key records
    /// `0x01` and `0x02` to the target process PSN.
    /// Returns both whether the activation record was posted (so callers know to deactivate)
    /// and whether both make-key records succeeded.
    @discardableResult
    static func activateAndMakeKey(
        targetPID: pid_t,
        windowID: CGWindowID,
        postActivateDelayUs: useconds_t = 120_000
    ) -> (activated: Bool, madeKey: Bool) {
        guard windowID != 0, postActivation(targetPID: targetPID, windowID: windowID, active: true) else {
            return (false, false)
        }
        if postActivateDelayUs > 0 {
            usleep(postActivateDelayUs)
        }
        var ok = true
        for kind: UInt8 in [0x01, 0x02] {
            let record = buildMakeKeyRecord(windowID: windowID, kind: kind)
            ok = postEventRecord(record, targetPID: targetPID, windowID: windowID) && ok
        }
        return (true, ok)
    }

    @discardableResult
    static func makeKey(
        targetPID: pid_t,
        windowID: CGWindowID,
        postActivateDelayUs: useconds_t = 120_000
    ) -> Bool {
        activateAndMakeKey(
            targetPID: targetPID,
            windowID: windowID,
            postActivateDelayUs: postActivateDelayUs
        ).madeKey
    }

    private static func postEventRecord(
        _ record: [UInt8],
        targetPID: pid_t,
        windowID: CGWindowID
    ) -> Bool {
        guard let postEventRecordTo, let psn = resolveProcessSerialNumber(targetPID: targetPID, windowID: windowID) else {
            return false
        }
        return psn.withUnsafeBytes { psnBytes in
            record.withUnsafeBufferPointer { recordBytes in
                postEventRecordTo(psnBytes.baseAddress!, recordBytes.baseAddress!) == 0
            }
        }
    }

    private static func resolveProcessSerialNumber(targetPID: pid_t, windowID: CGWindowID) -> [UInt32]? {
        if let getProcessForPID {
            var psn = [UInt32](repeating: 0, count: 2)
            if psn.withUnsafeMutableBytes({ getProcessForPID(targetPID, $0.baseAddress!) == 0 }) {
                return psn
            }
        }
        guard let mainConnectionID, let getWindowOwner, let getConnectionPSN else {
            return nil
        }
        var ownerConnection: UInt32 = 0
        guard getWindowOwner(mainConnectionID(), windowID, &ownerConnection) == 0, ownerConnection != 0 else {
            return nil
        }
        var psn = [UInt32](repeating: 0, count: 2)
        guard psn.withUnsafeMutableBytes({ getConnectionPSN(ownerConnection, $0.baseAddress!) == 0 }) else {
            return nil
        }
        return psn
    }

    static func cgWindowID(forAXWindow element: AXUIElement) -> CGWindowID? {
        guard let getWindowForAXElement else { return nil }
        var windowID: CGWindowID = 0
        guard getWindowForAXElement(element, &windowID) == .success, windowID != 0 else {
            return nil
        }
        return windowID
    }

    private static func extractEventRecord(from event: CGEvent) -> UnsafeMutableRawPointer? {
        let base = Unmanaged.passUnretained(event).toOpaque()
        for offset in [24, 32, 16] {
            let slot = base.advanced(by: offset).assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
            if let pointer = slot.pointee {
                return pointer
            }
        }
        return nil
    }

    private static func resolveSkyLight<T>(_ name: String, as type: T.Type) -> T? {
        loadSkyLight()
        return symbol(name, as: type)
    }

    private static func resolveHIServices<T>(_ name: String, as type: T.Type) -> T? {
        loadHIServices()
        return symbol(name, as: type)
    }

    private static func loadSkyLight() {
        _ = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    }

    private static func loadHIServices() {
        _ = dlopen(
            "/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices",
            RTLD_LAZY
        )
    }

    private static func symbol<T>(_ name: String, as _: T.Type) -> T? {
        guard let pointer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else {
            return nil
        }
        return unsafeBitCast(pointer, to: T.self)
    }
}
