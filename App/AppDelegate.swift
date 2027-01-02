import UIKit
#if !targetEnvironment(macCatalyst)
import AppIntents

@available(iOS 16.0, *)
struct OpenCarWithinIntent: AppIntent {
    static let title: LocalizedStringResource = "打开 CarWithin"
    static let openAppWhenRun = true

    func perform() async throws -> some IntentResult {
        // Shortcuts brings the app forward. Projection follows its own settings.
        .result()
    }
}

@available(iOS 16.0, *)
struct StartLocalCarPlayIntent: AppIntent {
    static let title: LocalizedStringResource = "启动本机 CarPlay"
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        SceneDelegate.routeProjection(.start)
        return .result()
    }
}

@available(iOS 16.0, *)
struct StopCarPlayIntent: AppIntent {
    static let title: LocalizedStringResource = "停止 CarPlay"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        SceneDelegate.routeProjection(.stop)
        return .result()
    }
}

@available(iOS 16.0, *)
struct RaiseMediaVolumeIntent: AppIntent {
    static let title: LocalizedStringResource = "调大媒体音量"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        try SceneDelegate.adjustMediaVolume(.raise)
        return .result()
    }
}

@available(iOS 16.0, *)
struct LowerMediaVolumeIntent: AppIntent {
    static let title: LocalizedStringResource = "调小媒体音量"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        try SceneDelegate.adjustMediaVolume(.lower)
        return .result()
    }
}

@available(iOS 16.0, *)
struct MuteMediaVolumeIntent: AppIntent {
    static let title: LocalizedStringResource = "媒体静音"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        try SceneDelegate.adjustMediaVolume(.percentage(0))
        return .result()
    }
}

@available(iOS 16.0, *)
struct SetMediaVolumeIntent: AppIntent {
    static let title: LocalizedStringResource = "设置媒体音量"
    static let openAppWhenRun = false

    // Keep the numeric parameter used by saved shortcuts. Siri supplies the
    // spoken level instead, so only the relevant value appears in the editor.
    @Parameter(title: "音量百分比", controlStyle: .field, inclusiveRange: (0, 100),
               requestValueDialog: "请说出 0 到 100 之间的音量数值。")
    var percentage: Int?

    @Parameter(title: "口令数值")
    var level: SpokenVolumeLevel?

    static var parameterSummary: some ParameterSummary {
        When(\.$level, .hasAnyValue) {
            Summary("将媒体音量设为 \(\.$level)%")
        } otherwise: {
            Summary("将媒体音量设为 \(\.$percentage)%")
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        guard let value = level?.id ?? percentage, (0...100).contains(value) else {
            throw $percentage.needsValueError("请输入 0 到 100 之间的整数。")
        }
        try SceneDelegate.adjustMediaVolume(.percentage(value))
        return .result()
    }
}

// Siri needs a finite set of spoken values.
@available(iOS 16.0, *)
struct SpokenVolumeLevel: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "音量百分比"
    static let defaultQuery = Query()
    let id: Int
    var displayRepresentation: DisplayRepresentation { .init(title: "\(id)") }

    struct Query: EntityQuery {
        func entities(for identifiers: [Int]) async throws -> [SpokenVolumeLevel] {
            identifiers.filter { (0...100).contains($0) }.map(SpokenVolumeLevel.init(id:))
        }

        func suggestedEntities() async throws -> [SpokenVolumeLevel] {
            (0...100).map(SpokenVolumeLevel.init(id:))
        }
    }
}

@available(iOS 16.0, *)
struct CarWithinShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartLocalCarPlayIntent(), phrases: [
            "\(.applicationName) 启动本机 CarPlay"
        ], shortTitle: "启动本机 CarPlay", systemImageName: "play.fill")
        AppShortcut(intent: StopCarPlayIntent(), phrases: [
            "\(.applicationName) 停止 CarPlay"
        ], shortTitle: "停止 CarPlay", systemImageName: "stop.fill")
        AppShortcut(intent: RaiseMediaVolumeIntent(), phrases: [
            "\(.applicationName) 声音大一点"
        ], shortTitle: "调大媒体音量", systemImageName: "speaker.wave.3.fill")
        AppShortcut(intent: LowerMediaVolumeIntent(), phrases: [
            "\(.applicationName) 声音小一点"
        ], shortTitle: "调小媒体音量", systemImageName: "speaker.wave.1.fill")
        AppShortcut(intent: MuteMediaVolumeIntent(), phrases: [
            "\(.applicationName) 静音"
        ], shortTitle: "媒体静音", systemImageName: "speaker.slash.fill")
        AppShortcut(intent: SetMediaVolumeIntent(), phrases: [
            "\(.applicationName) 声音 \(\.$level)"
        ], shortTitle: "设置媒体音量", systemImageName: "slider.horizontal.3")
    }
}
#endif

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    #if !targetEnvironment(macCatalyst)
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        CarWithinShortcuts.updateAppShortcutParameters()
        return true
    }
    #endif

    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: "Receiver", sessionRole: connectingSceneSession.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private weak var receiverController: ReceiverViewController?
    private static var pendingProjection: ReceiverViewController.ProjectionCommand?

    private static var receiver: ReceiverViewController? {
        UIApplication.shared.connectedScenes.compactMap {
            ($0.delegate as? SceneDelegate)?.receiverController
        }.first
    }

    static func adjustMediaVolume(_ change: MediaVolumeChange) throws {
        guard MediaVolumeChange.siriEnabled else {
            throw HandlebarBluetoothControl.VolumeError.siriDisabled
        }
        if let receiver {
            try receiver.adjustMediaVolume(change)
        } else {
            // A background shortcut can run before a scene (and its button listener) exists.
            try HandlebarBluetoothControl().adjustMediaVolume(change)
        }
    }

    static func routeProjection(_ command: ReceiverViewController.ProjectionCommand) {
        // An intent can execute while Shortcuts is bringing the single main scene forward.
        if let receiver {
            receiver.handleProjectionCommand(command)
        } else {
            // A background stop with no scene cancels a queued start; never replay it on a later launch.
            pendingProjection = command == .start ? .start : nil
        }
    }

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: scene)
        let controller = ReceiverViewController()
        receiverController = controller
        let navigation = UINavigationController(rootViewController: controller)
        let appearance = UINavigationBarAppearance()
        appearance.configureWithDefaultBackground()
        appearance.titleTextAttributes = [.foregroundColor: UIColor.label]
        navigation.navigationBar.standardAppearance = appearance
        navigation.navigationBar.scrollEdgeAppearance = appearance
        navigation.navigationBar.tintColor = .systemBlue
        window.rootViewController = navigation
        window.makeKeyAndVisible()
        self.window = window
        if let command = Self.pendingProjection {
            Self.pendingProjection = nil
            controller.handleProjectionCommand(command)
        }
        if let url = connectionOptions.urlContexts.first?.url { controller.handleProjectionURL(url) }
    }

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        if let url = contexts.first?.url { receiverController?.handleProjectionURL(url) }
    }
}
