import CoreGraphics
import CUShared
import Foundation
import SwiftUI

/// How the guide asks for a grant. From macOS 27.3 the lists in System Settings take no dropped apps, and Accessibility
/// is "System & App Protection Override", with several dialogs before the grant.
enum PermissionGuideVariant: Equatable {
    case addToList
    case steps

    static let current = PermissionGuideVariant(systemVersion: ProcessInfo.processInfo.operatingSystemVersion)

    init(systemVersion: OperatingSystemVersion) {
        self = (systemVersion.majorVersion, systemVersion.minorVersion) >= (27, 3) ? .steps : .addToList
    }

    /// From macOS 27.3 `AXIsProcessTrusted` is also true when the user chose only some apps. Only full access lets the
    /// app post events. `CGPreflightPostEventAccess` keeps its first answer until the process ends: ask a new process.
    func hasFullAccessibility(trusted: Bool, postsEvents: @autoclosure () -> Bool) -> Bool {
        trusted && (self == .addToList || postsEvents())
    }
}

enum PermissionGuideDirection: Equatable {
    case up, left, right

    var symbolName: String {
        switch self {
        case .up: "arrow.up"
        case .left: "arrow.left"
        case .right: "arrow.right"
        }
    }
}

/// The step guide stands beside System Settings: the dialogs of macOS 27.3 reach below its window. With no room on
/// either side it covers only the sidebar, as the switches and the dialogs' buttons are farther right or lower.
struct PermissionGuidePlacement: Equatable {
    let frame: CGRect
    let settingsDirection: PermissionGuideDirection

    static func beside(
        _ settings: CGRect, in screen: CGRect, height: (CGFloat) -> CGFloat
    ) -> PermissionGuidePlacement {
        let gap: CGFloat = 8, inset: CGFloat = 12
        let preferredWidth: CGFloat = 336, minimumWidth: CGFloat = 250
        let rightRoom = screen.maxX - inset - settings.maxX - gap
        let leftRoom = settings.minX - gap - screen.minX - inset
        let onRight = rightRoom >= preferredWidth || (rightRoom >= minimumWidth && rightRoom >= leftRoom)
        let width = max(minimumWidth, min(preferredWidth, onRight ? rightRoom : leftRoom))
        let panelHeight = height(width)
        let x = onRight ? settings.maxX + gap : settings.minX - gap - width
        return PermissionGuidePlacement(
            frame: CGRect(
                x: max(screen.minX + inset, min(x, screen.maxX - inset - width)),
                y: max(screen.minY + inset, min(settings.maxY - panelHeight, screen.maxY - inset - panelHeight)),
                width: width,
                height: panelHeight
            ),
            settingsDirection: onRight ? .left : .right
        )
    }
}

/// The step guide's words. Between `**` is what to click or choose, with the name that macOS 27.3 shows in that language.
struct PermissionGuideSteps: Equatable {
    let title: String
    let copyAction: String
    let copiedHint: String
    /// What VoiceOver says of a step that is done.
    let done: String
    /// In place of the `override` step after a click on the blue button. The removal that follows is the `remove` step.
    let astray: String
    private let words: [PermissionGuideProgress.Step: String]

    subscript(step: PermissionGuideProgress.Step) -> String { words[step] ?? "" }

    static func make(pane: PermissionPane, appDisplayName app: String, localeIdentifier: String?) -> PermissionGuideSteps {
        let locale = (localeIdentifier ?? Locale.preferredLanguages.first ?? "en").lowercased()
        let hongKong = locale.hasPrefix("zh-hk") || locale.hasPrefix("zh-mo")
            || locale.hasPrefix("zh-hant-hk") || locale.hasPrefix("zh-hant-mo")
        if hongKong || locale.hasPrefix("zh-hant") || locale.hasPrefix("zh-tw") {
            return PermissionGuideSteps(
                title: pane == .accessibility ? "允許控制 Mac" : "允許錄製螢幕",
                copyAction: "列表中沒有？複製 App 路徑",
                copiedHint: pane == .accessibility
                    ? "點 + › 選擇\(hongKong ? "" : " ")App⋯，按 ⇧⌘G 貼上" : "點 +，按 ⇧⌘G 貼上",
                done: "已完成",
                astray: "點錯了：先點「**完成**」，再移除它",
                words: [
                    .remove: "選取 **\(app)**，點 **−**",
                    .add: "點 **+**，選 **\(app)**",
                    .override: "點「**覆蓋系統\(hongKong ? "保護" : "防護")**」，別點藍色按鈕",
                    .allow: "逐條點「**好**」，再點底部的「**允許⋯**」",
                    .answer: "系統詢問時，點「**打開系統設定**」",
                    .turnOn: "打開 **\(app)**",
                    .later: "問是否結束時，點「**稍後**」",
                ]
            )
        }
        if locale.hasPrefix("zh") {
            return PermissionGuideSteps(
                title: pane == .accessibility ? "允许控制 Mac" : "允许录制屏幕",
                copyAction: "列表中没有？复制 App 路径",
                copiedHint: pane == .accessibility ? "点 + › 选取App…，按 ⇧⌘G 粘贴" : "点 +，按 ⇧⌘G 粘贴",
                done: "已完成",
                astray: "点错了：先点“**完成**”，再移除它",
                words: [
                    .remove: "选中 **\(app)**，点 **−**",
                    .add: "点 **+**，选 **\(app)**",
                    .override: "点“**覆盖系统保护**”，别点蓝色按钮",
                    .allow: "逐条点“**好**”，再点底部的“**允许…**”",
                    .answer: "系统询问时，点“**打开系统设置**”",
                    .turnOn: "打开 **\(app)**",
                    .later: "问是否退出时，点“**以后**”",
                ]
            )
        }
        return PermissionGuideSteps(
            title: pane == .accessibility ? "Allow control of this Mac" : "Allow screen recording",
            copyAction: "Not in the list? Copy app path",
            copiedHint: pane == .accessibility ? "+ › Choose App…, then ⇧⌘G and paste" : "Click +, then ⇧⌘G and paste",
            done: "Done",
            astray: "Undo that: **Done**, then remove it",
            words: [
                .remove: "Select **\(app)**, click **−**",
                .add: "Click **+**, choose **\(app)**",
                .override: "Click **Override…**, not the blue button",
                .allow: "Click **OK** on each, then **Allow…**",
                .answer: "When asked, **Open System Settings**",
                .turnOn: "Turn on **\(app)**",
                .later: "If asked to quit, click **Later**",
            ]
        )
    }

    /// `words` with the parts between `**` in `emphasis`.
    static func text(_ words: String, emphasis: Font.Weight) -> AttributedString {
        words.components(separatedBy: "**").enumerated().reduce(into: AttributedString()) { text, part in
            var run = AttributedString(part.element)
            if !part.offset.isMultiple(of: 2) { run.font = .system(size: PermissionGuideLook.textSize, weight: emphasis) }
            text += run
        }
    }
}
