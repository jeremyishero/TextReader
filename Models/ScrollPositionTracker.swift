import Foundation

/// 滚动位置候选缓存：段落 onAppear 只写这里（普通属性，不触发 SwiftUI 重算），
/// 滚动停止后由 ReadingView 统一读出并写入 @State，避免滚动时每段 setState 造成的卡顿。
final class ScrollPositionTracker: ObservableObject {
    /// 最近出现的段落索引（只写不发布，故不会触发视图刷新）
    var candidate: Int? = nil
}
