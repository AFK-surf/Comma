import CoreGraphics
import CUShared
import Foundation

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

/// The step guide's words. Button names are the ones macOS 27.3 shows in that language. An app with only chosen apps
/// must be removed first: macOS offers full access only when the app is added.
struct PermissionGuideSteps: Equatable {
    let title: String
    let steps: [String]
    let copyAction: String
    let copiedHint: String

    static func make(
        pane: PermissionPane, appDisplayName app: String, localeIdentifier: String?, chosenAppsOnly: Bool = false
    ) -> PermissionGuideSteps {
        let locale = (localeIdentifier ?? Locale.preferredLanguages.first ?? "en").lowercased()
        let hongKong = locale.hasPrefix("zh-hk") || locale.hasPrefix("zh-mo")
            || locale.hasPrefix("zh-hant-hk") || locale.hasPrefix("zh-hant-mo")
        if hongKong || locale.hasPrefix("zh-hant") || locale.hasPrefix("zh-tw") {
            return PermissionGuideSteps(
                title: pane == .accessibility ? "允許 \(app) 控制這台 Mac" : "允許 \(app) 錄製螢幕",
                steps: pane == .accessibility ? (chosenAppsOnly ? ["在列表中點擊 \(app)，再點擊 − 將它移除"] : []) + [
                    "點擊 +，在「最近要求」中選擇 \(app)。沒有的話，點擊「選擇\(hongKong ? "" : " ")App⋯」",
                    "在下一個視窗點擊「覆蓋系統\(hongKong ? "保護" : "防護")」，不要點擊藍色的「選擇App」",
                    "閱讀每則警告並點擊「好」，再點擊底部的允許按鈕並輸入密碼",
                ] : [
                    "如果出現系統提示，點擊「打開系統設定」",
                    "在上方的列表中開啟 \(app)，並按提示輸入密碼。沒有的話，點擊該列表的 +",
                    "如果系統要求結束 App，點擊「稍後」",
                ],
                copyAction: "列表中沒有？複製 App 路徑",
                copiedHint: "已複製。在選檔視窗按 ⇧⌘G 貼上"
            )
        }
        if locale.hasPrefix("zh") {
            return PermissionGuideSteps(
                title: pane == .accessibility ? "允许 \(app) 控制这台 Mac" : "允许 \(app) 录制屏幕",
                steps: pane == .accessibility ? (chosenAppsOnly ? ["在列表中点击 \(app)，再点击 − 将它移除"] : []) + [
                    "点击 +，在“最近请求”中选择 \(app)。没有的话，点击“选取App…”",
                    "在下一个窗口点击“覆盖系统保护”，不要点击蓝色的“选取App”",
                    "阅读每条警告并点击“好”，再点击底部的允许按钮并输入密码",
                ] : [
                    "如果出现系统提示，点击“打开系统设置”",
                    "在上方的列表中打开 \(app)，并按提示输入密码。没有的话，点击该列表的 +",
                    "如果系统要求退出 App，点击“以后”",
                ],
                copyAction: "列表中没有？复制 App 路径",
                copiedHint: "已复制。在选文件窗口按 ⇧⌘G 粘贴"
            )
        }
        return PermissionGuideSteps(
            title: pane == .accessibility ? "Allow \(app) to control your Mac" : "Allow \(app) to record your screen",
            steps: pane == .accessibility ? (chosenAppsOnly ? ["Click \(app) in the list, then click − to remove it"] : []) + [
                "Click +, then choose \(app) under Recently Requested. If it is not there, click Choose App…",
                "In the next dialog, click Override System Protections, not the blue Choose Apps",
                "Read each warning and click OK, then click the Allow button at the bottom and enter your password",
            ] : [
                "If macOS shows a message, click Open System Settings",
                "Turn on \(app) in the upper list, and enter your password if asked. If it is not there, click + below that list",
                "If macOS asks to quit the app, click Later",
            ],
            copyAction: "Not in the list? Copy app path",
            copiedHint: "Copied. Press ⇧⌘G in the file window"
        )
    }
}
