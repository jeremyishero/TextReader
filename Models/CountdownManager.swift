import Foundation
import Combine
import UIKit

/// 朗读倒计时：播放开始后按设置分钟数计时，到点停止朗读并退到后台。
/// 暂停时计时暂停、继续时接着走；停止/自然播完时清零。
@MainActor
final class CountdownManager: ObservableObject {
    @Published var remainingSeconds: Int = 0     // 0 = 未在计时
    @Published var isCounting: Bool = false

    private var task: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private weak var player: TTSPlayer?
    private weak var settings: AppSettings?

    init(player: TTSPlayer, settings: AppSettings) {
        self.player = player
        self.settings = settings
        // 监听播放状态：true 启动/恢复计时，false 暂停计时
        player.$isPlaying
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] playing in
                guard let self else { return }
                if playing { self.startOrResume() } else { self.pause() }
            }
            .store(in: &cancellables)
        // 会话结束（用户点停止 / 自然播完）→ 倒计时归零，下次起播重新计
        player.$sessionEnded
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reset() }
            .store(in: &cancellables)
    }

    /// 用户改设置时调用：若正在计时，按新分钟数重置剩余时间。
    func settingsChanged() {
        guard let settings, isCounting else { return }
        remainingSeconds = max(0, settings.countdownMinutes * 60)
    }

    private func startOrResume() {
        guard let settings, settings.countdownMinutes > 0 else { return }
        // 从暂停恢复：remainingSeconds > 0 且 task 已取消时继续；否则重新计
        if remainingSeconds <= 0 {
            remainingSeconds = settings.countdownMinutes * 60
        }
        isCounting = true
        task?.cancel()
        task = Task { [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                if Task.isCancelled { return }
                self.remainingSeconds -= 1
                if self.remainingSeconds <= 0 {
                    self.remainingSeconds = 0
                    self.isCounting = false
                    self.fireTimeout()
                    return
                }
            }
        }
    }

    private func pause() {
        task?.cancel()
        task = nil
        // 保留 remainingSeconds，供继续播放时接着走
    }

    private func reset() {
        task?.cancel()
        task = nil
        remainingSeconds = 0
        isCounting = false
    }

    private func fireTimeout() {
        AppLogger.log("倒计时到点：停止朗读并退到后台")
        player?.stop()
        reset()
        // iOS 无公开 API 主动退出 App：退到后台（等效按 Home 键），安全且不会被判崩溃
        UIApplication.shared.perform(#selector(NSXPCConnection.suspend))
    }

    deinit { task?.cancel() }
}
