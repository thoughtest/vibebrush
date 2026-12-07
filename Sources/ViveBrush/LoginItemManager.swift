import AppKit
import OSLog
import ServiceManagement
import SwiftUI

enum LoginItemStatus: Equatable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound

    init(_ status: SMAppService.Status) {
        switch status {
        case .notRegistered: self = .notRegistered
        case .enabled: self = .enabled
        case .requiresApproval: self = .requiresApproval
        case .notFound: self = .notFound
        @unknown default: self = .notRegistered
        }
    }
}

protocol LoginItemService {
    var status: LoginItemStatus { get }
    func register() throws
    func unregister() throws
    func openSystemSettings()
}

struct SystemLoginItemService: LoginItemService {
    var status: LoginItemStatus { LoginItemStatus(SMAppService.mainApp.status) }

    func register() throws {
        try SMAppService.mainApp.register()
    }

    func unregister() throws {
        try SMAppService.mainApp.unregister()
    }

    func openSystemSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

struct LoginItemNotice: Equatable {
    let title: String
    let message: String
    let showsOpenSettings: Bool
}

@MainActor
final class LoginItemManager: ObservableObject {
    static let requiresApprovalMessage = "시스템 설정 → 일반 → 로그인 항목에서 ViveBrush를 허용해 주세요."
    static let restoreAfterUpdateKey = "restoreLoginItemAfterSparkleUpdate"

    @Published private(set) var status: LoginItemStatus
    @Published private(set) var statusMessage: String?

    var isEnabled: Bool { status == .enabled }

    private let service: any LoginItemService
    private let bundlePathProvider: () -> String
    private let userDefaults: UserDefaults
    private let noticePresenter: @MainActor (LoginItemNotice, @escaping @MainActor () -> Void) -> Void
    private let logger = Logger(subsystem: "com.vivebrush.app", category: "LoginItem")

    init(
        service: any LoginItemService = SystemLoginItemService(),
        bundlePathProvider: @escaping () -> String = { Bundle.main.bundleURL.path },
        userDefaults: UserDefaults = .standard,
        noticePresenter: (@MainActor (LoginItemNotice, @escaping @MainActor () -> Void) -> Void)? = nil
    ) {
        self.service = service
        self.bundlePathProvider = bundlePathProvider
        self.userDefaults = userDefaults
        self.noticePresenter = noticePresenter ?? Self.presentAlert
        self.status = service.status
        if self.status == .requiresApproval {
            self.statusMessage = Self.requiresApprovalMessage
        }
    }

    nonisolated static func registrationError(bundlePath: String) -> String? {
        let normalizedPath = URL(fileURLWithPath: bundlePath).path
        guard !normalizedPath.hasPrefix("/Volumes/") else {
            return "먼저 ViveBrush.app을 응용 프로그램 폴더로 옮긴 뒤 자동 시작을 켜세요."
        }
        guard URL(fileURLWithPath: normalizedPath).pathExtension == "app" else {
            return "앱 번들(.app)에서 실행할 때만 로그인 시 자동 시작을 설정할 수 있습니다."
        }
        return nil
    }

    func refresh() {
        let nextStatus = service.status
        if status != nextStatus {
            status = nextStatus
        }
        switch nextStatus {
        case .requiresApproval:
            statusMessage = Self.requiresApprovalMessage
        case .enabled:
            statusMessage = nil
        case .notRegistered, .notFound:
            if statusMessage == Self.requiresApprovalMessage {
                statusMessage = nil
            }
        }
    }

    func setEnabled(_ enabled: Bool, interactive: Bool = true) {
        if enabled {
            enable(interactive: interactive)
        } else {
            disable(interactive: interactive)
        }
    }

    func openSystemSettings() {
        service.openSystemSettings()
    }

    func prepareForSparkleUpdate() {
        refresh()
        if isEnabled {
            userDefaults.set(true, forKey: Self.restoreAfterUpdateKey)
        } else {
            userDefaults.removeObject(forKey: Self.restoreAfterUpdateKey)
        }
    }

    func cancelSparkleUpdateRestore() {
        userDefaults.removeObject(forKey: Self.restoreAfterUpdateKey)
    }

    func restoreAfterUpdateIfNeeded() {
        guard userDefaults.bool(forKey: Self.restoreAfterUpdateKey) else {
            refresh()
            return
        }
        userDefaults.removeObject(forKey: Self.restoreAfterUpdateKey)
        refresh()
        guard status != .enabled, Self.registrationError(bundlePath: bundlePathProvider()) == nil else {
            return
        }
        setEnabled(true, interactive: false)
    }

    private func enable(interactive: Bool) {
        if let error = Self.registrationError(bundlePath: bundlePathProvider()) {
            refresh()
            statusMessage = error
            if interactive {
                noticePresenter(
                    LoginItemNotice(
                        title: "로그인 시 자동 시작을 켤 수 없습니다",
                        message: error,
                        showsOpenSettings: false
                    ),
                    {}
                )
            }
            return
        }

        do {
            try service.register()
            refresh()
            switch status {
            case .enabled:
                statusMessage = nil
            case .requiresApproval:
                statusMessage = Self.requiresApprovalMessage
                if interactive {
                    service.openSystemSettings()
                }
            case .notRegistered, .notFound:
                let message = "시스템에서 로그인 시 자동 시작 등록을 확인하지 못했습니다. 응용 프로그램 폴더의 ViveBrush.app에서 다시 시도하거나 시스템 설정 → 일반 → 로그인 항목에서 직접 추가해 주세요."
                statusMessage = message
                if interactive {
                    presentSettingsNotice(title: "자동 시작 확인 필요", message: message)
                }
            }
        } catch {
            refresh()
            if status == .enabled {
                statusMessage = nil
                return
            }
            if status == .requiresApproval {
                statusMessage = Self.requiresApprovalMessage
                if interactive {
                    service.openSystemSettings()
                }
                return
            }
            let message = "로그인 시 자동 시작을 등록하지 못했습니다. (\(error.localizedDescription))\n\n시스템 설정 → 일반 → 로그인 항목에서도 직접 추가할 수 있습니다."
            statusMessage = message
            logger.error("Failed to register login item: \(error.localizedDescription, privacy: .public)")
            if interactive {
                presentSettingsNotice(title: "자동 시작 등록 실패", message: message)
            }
        }
    }

    private func disable(interactive: Bool) {
        userDefaults.removeObject(forKey: Self.restoreAfterUpdateKey)
        do {
            try service.unregister()
            refresh()
            switch status {
            case .notRegistered, .notFound:
                statusMessage = nil
            case .requiresApproval:
                statusMessage = Self.requiresApprovalMessage
            case .enabled:
                let message = "시스템 설정 → 일반 → 로그인 항목에서 자동 시작을 직접 꺼 주세요."
                statusMessage = message
                if interactive {
                    presentSettingsNotice(title: "자동 시작 해제 확인 필요", message: message)
                }
            }
        } catch {
            refresh()
            if status == .notRegistered || status == .notFound {
                statusMessage = nil
                return
            }
            let message = "로그인 시 자동 시작을 해제하지 못했습니다. (\(error.localizedDescription))\n\n시스템 설정 → 일반 → 로그인 항목에서 직접 끌 수 있습니다."
            statusMessage = message
            logger.error("Failed to unregister login item: \(error.localizedDescription, privacy: .public)")
            if interactive {
                presentSettingsNotice(title: "자동 시작 해제 실패", message: message)
            }
        }
    }

    private func presentSettingsNotice(title: String, message: String) {
        noticePresenter(
            LoginItemNotice(title: title, message: message, showsOpenSettings: true),
            { [weak self] in self?.openSystemSettings() }
        )
    }

    private static func presentAlert(
        notice: LoginItemNotice,
        onOpenSettings: @escaping @MainActor () -> Void
    ) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = notice.title
        alert.informativeText = notice.message
        if notice.showsOpenSettings {
            alert.addButton(withTitle: "시스템 설정 열기")
            alert.addButton(withTitle: "닫기")
            if alert.runModal() == .alertFirstButtonReturn {
                onOpenSettings()
            }
        } else {
            alert.addButton(withTitle: "확인")
            _ = alert.runModal()
        }
    }
}

struct LoginItemToggle: View {
    @ObservedObject var loginItem: LoginItemManager
    var onBeforeAction: () -> Void = {}

    var body: some View {
        Toggle("로그인 시 자동 시작", isOn: Binding(
            get: { loginItem.isEnabled },
            set: { enabled in
                onBeforeAction()
                loginItem.setEnabled(enabled, interactive: true)
            }
        ))
        .help("Mac에 로그인할 때 ViveBrush를 자동으로 시작합니다")
        .accessibilityIdentifier("loginItemToggle")

        if loginItem.status == .requiresApproval {
            Button("시스템 설정에서 자동 시작 허용…") {
                onBeforeAction()
                loginItem.openSystemSettings()
            }
            .accessibilityIdentifier("loginItemApprovalButton")
        }
    }
}
