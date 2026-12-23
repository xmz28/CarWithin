import UIKit

/// iPhone Duo 适配的集中入口。
///
/// 设计目标：把折叠屏相关的判断全部收拢到这一个文件里，上游改动业务代码时
/// 不会与适配逻辑互相污染，合并冲突只可能出现在本文件。
///
/// 原则：
/// - 只做「适配」，不改业务行为。所有 API 都用 `#available` 包住，
///   非 Duo 设备与旧系统走原有路径，行为完全不变。
/// - 布局用 `UIView.ReservedRegion`（折叠区 / 遮挡区），不用铰链角度。
///   Apple 明确要求：铰链角度用于交互与动效，布局必须用 reserved region。
/// - 不新增 Info.plist 键，不改变已声明的方向与场景配置。
enum DuoAdaptation {

    /// 视图当前生效的折叠分割区（`.division`）。
    ///
    /// 设备完全展开时分割区不生效，返回空数组；部分折叠（书本 / 笔记本姿态）时
    /// 返回把视图分成两半的区域。frame 已是本视图坐标系，且已含 margins。
    @MainActor
    static func activeDivisions(in view: UIView) -> [CGRect] {
        guard #available(iOS 27.1, *) else { return [] }
        return view.reservedRegions(kind: .division).map(\.frame)
    }

    /// 视图当前生效的遮挡区（`.occlusion`），例如摄像头、灵动岛、窗口控件。
    @MainActor
    static func activeOcclusions(in view: UIView) -> [CGRect] {
        guard #available(iOS 27.1, *) else { return [] }
        return view.reservedRegions(kind: .occlusion).map(\.frame)
    }

    /// 当前窗口所在屏幕的像素尺寸，用于替代 `UIScreen.main`。
    ///
    /// `UIScreen.main` 在双屏设备上语义有歧义（iOS 26 起已废弃），
    /// 且 iPhone Duo 开合时窗口尺寸会变化。这里改为从窗口场景读取，
    /// 没有可用场景时返回 nil，由调用方退回自身默认值，不再回退到 `UIScreen.main`。
    ///
    /// 场景与屏幕属于 UIKit 主线程对象，调用方常在后台队列（`@unchecked Sendable`
    /// 的网络会话初始化）里取值，因此这里统一同步切到主线程读取，
    /// 既避免后台访问 UIKit，也避免 Swift 并发隔离检查报错。
    ///
    /// - Returns: 屏幕的像素宽高；无法确定时返回 nil。
    static func activeScreenNativeSize() -> CGSize? {
        if Thread.isMainThread { return readScreenNativeSize() }
        return DispatchQueue.main.sync { readScreenNativeSize() }
    }

    /// 读取当前窗口场景所在屏幕的像素尺寸。只能在主线程调用。
    private static func readScreenNativeSize() -> CGSize? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        guard let bounds = scene?.screen.nativeBounds,
              bounds.width > 0, bounds.height > 0 else { return nil }
        return bounds.size
    }
}

/// 全屏视频容器：在约束更新阶段回调，让浮在画面上的控件避开折叠区。
///
/// Apple 要求在 `updateConstraints()` 里读取保留区域——UIKit 会追踪这里读到的
/// 区域，并在折叠状态变化时自动重跑。非 Duo 设备上回调不会产生任何布局变化。
final class DuoFullscreenContainer: UIView {
    /// 约束更新时调用，用于调整浮层控件位置。
    var onUpdateConstraints: (() -> Void)?

    override func updateConstraints() {
        onUpdateConstraints?()
        super.updateConstraints()
    }
}
