import AppIntents
import Foundation

@available(iOS 16.0, *)
struct ZeehoSignInError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@available(iOS 16.0, *)
struct ZeehoSignInIntent: AppIntent {
    static var title: LocalizedStringResource = "极核一键签到"
    static var description = IntentDescription(
        "无需打开 App，直接在后台执行极核一键签到与社区积分任务。",
        categoryName: "签到",
        searchKeywords: ["签到", "极核", "一键签到", "zeeho"]
    )
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> & ProvidesDialog {
        let (ok, summary) = await withCheckedContinuation { continuation in
            ZHDispatcher.shared().runOneClickSignin { ok, summary in
                continuation.resume(returning: (ok, summary))
            }
        }
        if !ok {
            throw ZeehoSignInError(message: summary)
        }

        // 仅在签到成功后刷新小组件快照；仅当快照校验 ok=true 且成功写入磁盘后才重载 WidgetKit。
        // 快照刷新失败不影响已经成功的签到结果。
        let updated = await withCheckedContinuation { continuation in
            ZHDispatcher.shared().refreshWidgetSnapshot { ok in
                continuation.resume(returning: ok)
            }
        }
        if updated {
            WidgetBridge.reloadAll()
        }

        return .result(value: summary, dialog: IntentDialog(stringLiteral: summary))
    }
}

@available(iOS 16.0, *)
struct ZeehoCheckSignInStatusIntent: AppIntent {
    static var title: LocalizedStringResource = "查询今日签到状态"
    static var description = IntentDescription(
        "无需打开 App，在后台只读查询今日是否已完成签到，返回布尔值供快捷指令「如果」条件判断。",
        categoryName: "签到",
        searchKeywords: ["签到状态", "今日签到", "查询签到", "极核", "zeeho"]
    )
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<Bool> {
        let (ok, signedToday, errorMessage) = await withCheckedContinuation { continuation in
            ZHDispatcher.shared().queryTodaySignInStatus { ok, signedToday, errorMessage in
                continuation.resume(returning: (ok, signedToday, errorMessage))
            }
        }
        if !ok {
            throw ZeehoSignInError(message: errorMessage ?? "查询今日签到状态失败")
        }
        return .result(value: signedToday)
    }
}

@available(iOS 16.0, *)
struct ZeehoShortcutsProvider: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ZeehoSignInIntent(),
            phrases: [
                "用\(.applicationName)一键签到",
                "用\(.applicationName)签到"
            ],
            shortTitle: "一键签到",
            systemImageName: "checkmark.circle.fill"
        )
        AppShortcut(
            intent: ZeehoCheckSignInStatusIntent(),
            phrases: [
                "用\(.applicationName)查询今日签到状态",
                "查询\(.applicationName)今日签到状态"
            ],
            shortTitle: "查询今日签到状态",
            systemImageName: "questionmark.circle.fill"
        )
    }
}

@objcMembers
@objc(ZeehoShortcutsBridge)
final class ZeehoShortcutsBridge: NSObject {
    @objc static func refreshShortcuts() {
        if #available(iOS 16.0, *) {
            ZeehoShortcutsProvider.updateAppShortcutParameters()
        }
    }
}
