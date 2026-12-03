import AppKit
import SwiftUI
import Combine

/// 管理悬浮面板：承载 SwiftUI 内容、应用置顶设置、记忆并恢复窗口位置。
@MainActor
final class WidgetWindowController: NSObject, NSWindowDelegate {

    let panel: FloatingPanel
    private let settings: AppSettings
    private let service: QuotaService?
    private var cancellables = Set<AnyCancellable>()

    static let defaultSize = NSSize(width: 320, height: 220)

    init(settings: AppSettings, service: QuotaService? = nil, rootView: some View) {
        self.settings = settings
        self.service = service

        let origin = settings.savedWindowOrigin()
            ?? CGPoint(x: 200, y: 400)
        
        let initialSize: NSSize
        if settings.isCollapsed {
            initialSize = NSSize(width: 120, height: 120)
        } else {
            initialSize = NSSize(width: 320, height: Self.expandedHeight(settings: settings, service: service))
        }
        
        let rect = NSRect(origin: origin, size: initialSize)
        self.panel = FloatingPanel(contentRect: rect)

        super.init()

        let hosting = NSHostingView(rootView: rootView)
        // 尺寸由控制器统一管理，避免 SwiftUI 的固有尺寸再次调整窗口。
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        hosting.frame = NSRect(origin: .zero, size: initialSize)
        panel.contentView = hosting
        panel.delegate = self

        // Observe settings changes and state changes to update window size
        var publishers = [
            settings.$selectedTab.map { _ in () }.eraseToAnyPublisher(),
            settings.$isCollapsed.map { _ in () }.eraseToAnyPublisher()
        ]
        if let service = service {
            publishers.append(service.$cursorState.map { _ in () }.eraseToAnyPublisher())
            publishers.append(service.$codexState.map { _ in () }.eraseToAnyPublisher())
            publishers.append(service.$antigravityState.map { _ in () }.eraseToAnyPublisher())
            publishers.append(service.$claudecodeState.map { _ in () }.eraseToAnyPublisher())
        }
        
        Publishers.MergeMany(publishers)
            // @Published 在 willSet 发出通知，下一轮主队列再读取已更新的状态。
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.recalculateWindowSize()
            }
            .store(in: &cancellables)
    }

    func show() {
        panel.orderFrontRegardless()
    }

    private func recalculateWindowSize() {
        let targetSize: NSSize
        if settings.isCollapsed {
            targetSize = NSSize(width: 120, height: 120)
        } else {
            targetSize = NSSize(width: 320, height: Self.expandedHeight(settings: settings, service: service))
        }
        updateWindowFrame(targetSize: targetSize)
    }

    /// 统一展开态高度计算，与 ContentView.currentExpandedHeight 保持同步。
    private static func expandedHeight(settings: AppSettings, service: QuotaService?) -> CGFloat {
        var height: CGFloat = 220
        guard let service = service else {
            return height + (settings.selectedTab == .antigravity ? 100 : 0)
        }
        let state: WidgetState
        switch settings.selectedTab {
        case .cursor: state = service.cursorState
        case .codex: state = service.codexState
        case .antigravity: state = service.antigravityState
        case .claudecode: state = service.claudecodeState
        }
        guard case .loaded(let snapshot) = state else { return height }
        if let windows = snapshot.secondaryWindows, !windows.isEmpty {
            let maxH = settings.selectedTab == .antigravity ? 120.0 : 56.0
            height += max(0.0, min(Double(windows.count) * 25.0, maxH) - 25.0)
        }
        if snapshot.historyRefreshFailed { height += 22 }
        if let recent = snapshot.recentRequests, !recent.isEmpty {
            height += 18 + RecentRequestsView.viewportHeight
        }
        if settings.selectedTab == .codex {
            height += 24
        }
        return height
    }

    private func updateWindowFrame(targetSize: NSSize) {
        var frame = panel.frame
        let diffHeight = targetSize.height - frame.size.height
        let diffWidth = targetSize.width - frame.size.width
        
        if abs(diffHeight) > 0.001 || abs(diffWidth) > 0.001 {
            frame.origin.y -= diffHeight
            frame.origin.x -= diffWidth
            frame.size = targetSize
            panel.setFrame(frame, display: true, animate: true)
        }
    }

    // MARK: - NSWindowDelegate

    func windowDidMove(_ notification: Notification) {
        settings.saveWindowOrigin(panel.frame.origin)
    }
}
