import Foundation

private struct TestError: Error, LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private final class MockLoginItemService: LoginItemService {
    var status: LoginItemStatus = .notRegistered
    var registerResult: LoginItemStatus = .enabled
    var unregisterResult: LoginItemStatus = .notRegistered
    var registerError: Error?
    var unregisterError: Error?
    var registerCalls = 0
    var unregisterCalls = 0
    var openSystemSettingsCalls = 0

    func register() throws {
        registerCalls += 1
        if let registerError {
            throw registerError
        }
        status = registerResult
    }

    func unregister() throws {
        unregisterCalls += 1
        if let unregisterError {
            throw unregisterError
        }
        status = unregisterResult
    }

    func openSystemSettings() {
        openSystemSettingsCalls += 1
    }
}

@main
struct LoginItemChecks {
    struct Failure: Error { let message: String }

    @MainActor
    static func main() throws {
        try bundlePathValidationChecks()
        try enableDisableFlowChecks()
        try approvalAndErrorChecks()
        try externalRefreshChecks()
        try sparkleUpdateRestoreChecks()
        print("PASS: bundle validation, toggle states, approval/error handling, and Sparkle restore checks")
    }

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        if !condition() { throw Failure(message: message) }
    }

    static func bundlePathValidationChecks() throws {
        try check(
            LoginItemManager.registrationError(bundlePath: "/Applications/ViveBrush.app") == nil,
            "Applications bundle path must be allowed"
        )
        try check(
            LoginItemManager.registrationError(bundlePath: "/Applications/ViveBrush.app/") == nil,
            "Trailing slash on .app path must still be recognized"
        )
        try check(
            LoginItemManager.registrationError(bundlePath: "/Users/tester/Applications/ViveBrush.app") == nil,
            "User Applications bundle path must be allowed"
        )
        let dmgError = LoginItemManager.registrationError(bundlePath: "/Volumes/ViveBrush/ViveBrush.app")
        try check(
            dmgError?.contains("응용 프로그램") == true,
            "Disk image bundle path must be rejected"
        )
        let rawBinaryError = LoginItemManager.registrationError(bundlePath: "/tmp/ViveBrush")
        try check(
            rawBinaryError?.contains(".app") == true,
            "Non-bundle executable path must be rejected"
        )
    }

    @MainActor
    static func enableDisableFlowChecks() throws {
        let suiteName = "com.vivebrush.tests.loginitem.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw Failure(message: "Could not allocate temporary UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let service = MockLoginItemService()
        var notices: [LoginItemNotice] = []
        let dmgManager = LoginItemManager(
            service: service,
            bundlePathProvider: { "/Volumes/ViveBrush 0.2.1/ViveBrush.app" },
            userDefaults: defaults,
            noticePresenter: { notice, _ in notices.append(notice) }
        )
        dmgManager.setEnabled(true, interactive: true)
        try check(service.registerCalls == 0, "DMG bundle must not call SMAppService register()")
        try check(!dmgManager.isEnabled, "DMG toggle must remain disabled")
        try check(notices.count == 1 && !notices[0].showsOpenSettings, "DMG warning notice expected")

        notices.removeAll()
        let manager = LoginItemManager(
            service: service,
            bundlePathProvider: { "/Applications/ViveBrush.app" },
            userDefaults: defaults,
            noticePresenter: { notice, _ in notices.append(notice) }
        )
        manager.setEnabled(true, interactive: true)
        try check(service.registerCalls == 1 && manager.isEnabled, "Valid app bundle must enable login item")
        try check(manager.statusMessage == nil && notices.isEmpty, "Successful enable must clear notices")

        manager.setEnabled(false, interactive: true)
        try check(service.unregisterCalls == 1 && !manager.isEnabled, "Disable must unregister login item")
        try check(manager.statusMessage == nil && notices.isEmpty, "Successful disable must clear notices")
    }

    @MainActor
    static func approvalAndErrorChecks() throws {
        let suiteName = "com.vivebrush.tests.loginitem.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw Failure(message: "Could not allocate temporary UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let service = MockLoginItemService()
        service.registerResult = .requiresApproval
        var notices: [LoginItemNotice] = []
        var openActionCount = 0
        let manager = LoginItemManager(
            service: service,
            bundlePathProvider: { "/Applications/ViveBrush.app" },
            userDefaults: defaults,
            noticePresenter: { notice, openSettings in
                notices.append(notice)
                if notice.showsOpenSettings {
                    openActionCount += 1
                    openSettings()
                }
            }
        )

        manager.setEnabled(true, interactive: true)
        try check(manager.status == .requiresApproval && !manager.isEnabled, "Approval status must stay off until approved")
        try check(manager.statusMessage == LoginItemManager.requiresApprovalMessage, "Expected approval guidance message")
        try check(service.openSystemSettingsCalls == 1, "Interactive approval state should open System Settings")
        try check(notices.isEmpty, "Approval state should direct to System Settings without redundant error alert")

        service.registerError = TestError(message: "Operation not permitted")
        service.status = .notRegistered
        manager.setEnabled(true, interactive: true)
        try check(!manager.isEnabled, "Failed registration must remain disabled")
        try check(manager.statusMessage?.contains("Operation not permitted") == true, "Failure must capture error detail")
        try check(notices.count == 1 && notices[0].showsOpenSettings, "Failure must show System Settings option")
        try check(openActionCount == 1 && service.openSystemSettingsCalls == 2, "Alert action must invoke openSystemSettings")

        // Already enabled despite thrown error should be treated as enabled.
        notices.removeAll()
        service.status = .enabled
        manager.setEnabled(true, interactive: true)
        try check(manager.isEnabled && manager.statusMessage == nil && notices.isEmpty,
                  "Already-enabled status after register() throw must be treated as success")

        // Unregister failure while still enabled must alert user.
        service.unregisterError = TestError(message: "Cannot remove item")
        manager.setEnabled(false, interactive: true)
        try check(manager.isEnabled && notices.count == 1 && notices[0].showsOpenSettings,
                  "Unregister failure while still enabled must present notice")

        // Already unregistered despite unregister() throw should clear cleanly.
        notices.removeAll()
        service.status = .notRegistered
        manager.setEnabled(false, interactive: true)
        try check(!manager.isEnabled && manager.statusMessage == nil && notices.isEmpty,
                  "Already-unregistered status after unregister() throw must be treated as success")
    }

    @MainActor
    static func externalRefreshChecks() throws {
        let suiteName = "com.vivebrush.tests.loginitem.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw Failure(message: "Could not allocate temporary UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let service = MockLoginItemService()
        let manager = LoginItemManager(
            service: service,
            bundlePathProvider: { "/Applications/ViveBrush.app" },
            userDefaults: defaults,
            noticePresenter: { _, _ in }
        )

        service.status = .requiresApproval
        manager.refresh()
        try check(manager.status == .requiresApproval && manager.statusMessage == LoginItemManager.requiresApprovalMessage,
                  "Refresh must pick up external .requiresApproval state")

        service.status = .enabled
        manager.refresh()
        try check(manager.isEnabled && manager.statusMessage == nil,
                  "Refresh must clear approval notice once externally enabled")

        service.status = .requiresApproval
        manager.refresh()
        service.status = .notRegistered
        manager.refresh()
        try check(!manager.isEnabled && manager.statusMessage == nil,
                  "Refresh must clear approval notice if externally removed")
    }

    @MainActor
    static func sparkleUpdateRestoreChecks() throws {
        let suiteName = "com.vivebrush.tests.loginitem.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw Failure(message: "Could not allocate temporary UserDefaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let service = MockLoginItemService()
        let current = LoginItemManager(
            service: service,
            bundlePathProvider: { "/Applications/ViveBrush.app" },
            userDefaults: defaults,
            noticePresenter: { _, _ in }
        )

        // When disabled, prepareForSparkleUpdate must not request restore.
        current.prepareForSparkleUpdate()
        try check(!defaults.bool(forKey: LoginItemManager.restoreAfterUpdateKey),
                  "Disabled login item must not schedule post-update restore")

        // When enabled and canceled, restore flag must be cleared.
        service.status = .enabled
        current.prepareForSparkleUpdate()
        try check(defaults.bool(forKey: LoginItemManager.restoreAfterUpdateKey),
                  "Enabled login item must record restore flag before Sparkle install")
        current.cancelSparkleUpdateRestore()
        try check(!defaults.bool(forKey: LoginItemManager.restoreAfterUpdateKey),
                  "Canceled update must clear restore flag")

        // Simulate Sparkle replacing ad-hoc app and dropping BTM registration.
        current.prepareForSparkleUpdate()
        service.status = .notRegistered
        service.registerResult = .enabled
        var relaunchNotices = 0
        let relaunched = LoginItemManager(
            service: service,
            bundlePathProvider: { "/Applications/ViveBrush.app" },
            userDefaults: defaults,
            noticePresenter: { _, _ in relaunchNotices += 1 }
        )
        relaunched.restoreAfterUpdateIfNeeded()
        try check(service.registerCalls == 1 && relaunched.isEnabled,
                  "Relaunched app must silently restore login item when macOS dropped ad-hoc entry")
        try check(!defaults.bool(forKey: LoginItemManager.restoreAfterUpdateKey),
                  "Restore flag must be consumed after one relaunch")
        try check(relaunchNotices == 0 && service.openSystemSettingsCalls == 0,
                  "Post-update restore must remain non-interactive")

        // If macOS requires approval after update, do not hijack focus on startup.
        service.status = .enabled
        relaunched.prepareForSparkleUpdate()
        service.status = .notRegistered
        service.registerResult = .requiresApproval
        let relaunchedApproval = LoginItemManager(
            service: service,
            bundlePathProvider: { "/Applications/ViveBrush.app" },
            userDefaults: defaults,
            noticePresenter: { _, _ in relaunchNotices += 1 }
        )
        relaunchedApproval.restoreAfterUpdateIfNeeded()
        try check(relaunchedApproval.status == .requiresApproval && service.openSystemSettingsCalls == 0,
                  "Startup approval state must update menu state without popping System Settings")
    }
}
