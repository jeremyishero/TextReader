import SwiftUI
import CoreLogic
import AVFoundation

struct ReadingView: View {
    @EnvironmentObject var store: DocumentStore
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var player: TTSPlayer
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    let item: DocumentItem

    @State private var text: String = ""
    @State private var paragraphs: [String] = []
    @State private var analysis: AnalysisResult?
    @State private var analysisSource: String?          // "cloud" / "local"
    @State private var isAnalyzing = false
    @State private var showAnalysis = false
    @State private var pendingStart: Int? = nil   // 断点续读起始段
    @State private var lastSaveAt = Date.distantPast
    @State private var analysisErrorMessage: String?
    @State private var statusMessage: String?           // 圆灯点击后显示的状态
    @State private var toast: String?
    @State private var toastTask: Task<Void, Never>?
    @State private var analysisTask: Task<Void, Never>?
    @State private var highlightIndex: Int?             // 正在朗读的段落
    @State private var segmentToParagraph: [String: Int] = [:]   // 朗读段 → 段落索引缓存（避免重复扫描与跳段）
    @State private var showModeDialog = false           // 整体解析：先选择本地/云端
    @State private var voiceOverrides: [String: String] = [:]    // 每文档声音配置：角色称呼 → 声音 identifier
    @State private var docBlacklist: [String] = []      // 每文档人名黑名单
    @State private var docWhitelist: [String] = []      // 每文档人名白名单
    @State private var docRules: [CustomRule] = []      // 每文档自定义朗读规则（≤20 条）
    @State private var showTOC = false                  // 章节目录
    @State private var chapterList: [(index: Int, title: String)] = []   // (段落索引, 章节标题)
    @State private var lastVisibleParagraph: Int? = nil        // 最近一次阅读所在段落（目录跳转 / 高亮）
    @State private var restoreParagraph: Int? = nil            // 重进时要滚回的段落
    @State private var pendingStartAnalyzed: Bool? = nil       // 断点续读保存时的分声模式
    @State private var entryProgress: ReadingProgress? = nil   // 进入页面时的进度快照（Banner 只显示一次）
    @State private var showBars = true                 // 顶部工具栏/底部播放条：10 秒无触摸后隐藏
    @State private var idleTask: Task<Void, Never>?    // 空闲隐藏计时器
    /// 左侧目录文字跳转后「仅显示、未落盘」的章节段落：停止播放/异常退出时落盘到此处。
    @State private var pendingDisplayParagraph: Int? = nil
    /// 普通朗读分块缓存：14 万块的大书，TextChunker().chunk 极慢且每次跳章都要用，
    /// 只在 loadText 时构建一次，全程复用（内存换 CPU）。
    @State private var plainChunksCache: [String] = []
    /// 段落索引 → 该段落首个朗读分块索引（单调递增），用于 O(log n) 查找章节起点。
    @State private var paragraphToChunk: [Int] = []
    @StateObject private var scrollTracker = ScrollPositionTracker()  // 滚动位置候选（避免逐段 setState）
    @State private var scrollSettleTask: Task<Void, Never>?           // 滚动停止后统一提交位置
    /// 打开小说的加载态：进入即显示"正在打开…"，重活在后台算，避免点击后毫无反应。
    @State private var isOpening = true
    @State private var openTask: Task<Void, Never>?                    // 后台加载任务（离页取消）

    // MARK: 阅读模式 / 听书模式
    /// false=听书模式（保持原有播放体验），true=阅读模式（纯阅读、无播放按钮）
    /// 用 v2 key：旧版 tag 写反导致存值与语义颠倒，换新 key 让所有人重置为默认听书模式。
    @AppStorage("readingMode_v2") private var readingMode = false
    /// false=连续滚动（不分页），true=按屏分页、左右滑动翻页
    @AppStorage("pagedMode") private var pagedMode = false
    /// 阅读模式下是否显示顶部信息/工具栏（进入或长按唤出后临时显示）
    @State private var showChrome = true
    @State private var chromeTask: Task<Void, Never>?      // 信息栏自动隐藏计时
    /// 分页模式下每页包含的段落索引（按屏幕可容纳字数预分组）
    @State private var pageGroups: [[Int]] = []
    @State private var currentPage = 0

    /// item 是进入页面时的值快照；进度写入 store 后不会回写到 item，
    /// 因此统一从 store 取最新进度，保证续读用的是刚保存的值。
    private var currentProgress: ReadingProgress? {
        store.documents.first { $0.id == item.id }?.progress
    }

    /// 阅读页整屏背景：深色模式固定黑底白字；浅色模式用用户设置的护眼色。
    private var readingBackground: Color {
        colorScheme == .dark ? Color.black : Color(hex: settings.readingBgHex)
    }
    private var readingTextColor: Color {
        colorScheme == .dark ? Color.white : Color.primary
    }

    // MARK: 工具栏自动隐藏（10 秒无触摸）
    /// 有触摸/点击：立即显示工具栏并重置 10 秒计时
    private func wakeBars() {
        showBars = true
        player.barsHidden = false
        idleTask?.cancel()
        idleTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 10_000_000_000)   // 10 秒
            guard !Task.isCancelled else { return }
            showBars = false
            player.barsHidden = true     // 跨层通知根视图的底部播放条隐藏
        }
    }

    private func stopIdleTimer() {
        idleTask?.cancel()
        idleTask = nil
        showBars = true
        player.barsHidden = false
    }

    // MARK: 阅读模式（纯阅读 / 分页）

    /// 阅读模式切换：进入时停止朗读、隐藏底部播放条并显示信息栏；回到听书模式恢复播放条。
    private func setReadingMode(_ on: Bool) {
        readingMode = on
        if on {
            if player.isPlaying { player.stop() }
            player.barsHidden = true
            showChrome = true
            revealChrome(for: 5)   // 进入阅读模式：信息显示 5 秒后收起
            buildPageGroups()
        } else {
            player.barsHidden = false
            showChrome = true
            chromeTask?.cancel()
        }
    }

    /// 显示信息栏并在指定秒数后自动隐藏（阅读模式）。
    private func revealChrome(for seconds: Double) {
        showChrome = true
        chromeTask?.cancel()
        chromeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            showChrome = false
        }
    }

    /// 按屏幕容量把段落预分组为「页」：以每页约可容纳的字符数估算，避免逐段测量开销。
    private func buildPageGroups() {
        guard pagedMode, !paragraphs.isEmpty else { pageGroups = []; return }
        // 一屏约容纳的字符数（中文，随字号/屏高略有出入，作为分页粒度）
        let charsPerPage = 900
        var groups: [[Int]] = []
        var current: [Int] = []
        var acc = 0
        for (i, p) in paragraphs.enumerated() {
            current.append(i)
            acc += p.count
            if acc >= charsPerPage {
                groups.append(current)
                current = []
                acc = 0
            }
        }
        if !current.isEmpty { groups.append(current) }
        pageGroups = groups
        // 让当前阅读段落落在对应页
        if let para = lastVisibleParagraph ?? highlightIndex {
            currentPage = groups.firstIndex { $0.contains(para) } ?? 0
        }
    }

    /// 分页翻页：更新当前页并记录该页末段为阅读位置
    private func turnPage(to newPage: Int) {
        guard pageGroups.indices.contains(newPage) else { return }
        currentPage = newPage
        if let last = pageGroups[newPage].last {
            lastVisibleParagraph = last
            highlightIndex = last
            let seg = nearestSegmentIndex(forParagraph: last) ?? 0
            store.updateReadingPosition(documentId: item.id, paragraphIndex: last,
                                        segmentIndex: seg, analyzed: false)
        }
    }

    /// 滚动停止 0.4 秒后一次性提交阅读位置，避免逐段 onAppear 频繁 setState 导致卡顿。
    private func scheduleScrollSettle() {
        scrollSettleTask?.cancel()
        scrollSettleTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, let candidate = scrollTracker.candidate else { return }
            if lastVisibleParagraph != candidate {
                lastVisibleParagraph = candidate
            }
        }
    }

    /// 上次读到的位置对应章节（用于左上角 Banner 显示"第N章 标题"）。
    /// 分声模式取解析段的文本，普通模式取分块文本；两者都按保存时的模式还原。
    private var entryChapterText: String? {
        guard let p = entryProgress else { return nil }
        let segTexts: [String]
        if p.analyzed, let a = analysis, !a.segments.isEmpty {
            segTexts = a.segments.map { $0.text }
        } else {
            segTexts = plainChunksCache   // 用缓存，避免 14 万块重复分块
        }
        guard segTexts.indices.contains(p.segmentIndex) else { return nil }
        return ChapterLocator.describe(segmentText: segTexts[p.segmentIndex], fullText: text)
    }

    var body: some View {
        VStack(spacing: 0) {
            // 阅读模式 / 听书模式二选一开关：始终显示（否则信息栏收起后无法切回模式）。
            // 放在正文顶部，不用 navigationBar principal，避免 inline 标题 + leading 双按钮挤掉不渲染。
            modeSwitch
                .padding(.horizontal)
                .padding(.top, 6)
                .padding(.bottom, 2)
            // 顶部进度 + 继续朗读按钮：与工具栏一起隐藏/显现（阅读模式下不显示）
            if chromeVisible && !readingMode, let p = entryProgress {
                BannerView(text: "上次读到第 \(p.segmentIndex + 1) 段" + (entryChapterText.map { " · \($0)" } ?? "")) {
                    pendingStart = p.segmentIndex
                    pendingStartAnalyzed = p.analyzed   // 按保存时的分声模式还原分段体系
                    entryProgress = nil                // 用过即隐藏，避免朗读推进时反复刷新
                    player.requestStartPlayback(from: p.segmentIndex)
                }
            }
            if isOpening {
                // 打开即显示反馈：后台加载期间不让用户面对空白/旧界面
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在打开…")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if paragraphs.isEmpty {
                ScrollView {
                    Text("（未能提取到文本，可能是扫描版 PDF 或空文件）")
                        .padding()
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else if readingMode && pagedMode {
                pagedContentView()
            } else {
                // 分段懒加载渲染：整本小说也不会卡死；朗读时同步高亮并自动滚动到当前段
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(paragraphs.indices, id: \.self) { idx in
                                ParagraphRow(text: paragraphs[idx],
                                             isHighlighted: highlightIndex == idx,
                                             index: idx,
                                             textColor: readingTextColor,
                                             onPlayFromHere: {
                                                playFromParagraph(idx)
                                             })
                                    // 手动滚动阅读时记录可见段落；朗读中由 onReceive 的高亮链路负责，避免互相覆盖。
                                    // 关键：滚动时每段都会 onAppear，直接写 @State 会频繁触发整页重算造成卡顿；
                                    // 这里先写入不触发刷新的候选缓存，滚动停止后再统一提交。
                                    .onAppear {
                                        if !player.isPlaying {
                                            scrollTracker.candidate = idx
                                            scheduleScrollSettle()
                                        }
                                    }
                            }
                        }
                        .padding()
                    }
                    // 注意：上下滑动(滚动)刻意不唤醒工具栏——阅读时不应被按钮打扰；
                    // 只有点击/其它触摸才唤醒（见最外层 TapGesture）。
                    .onReceive(player.$nowSpeakingText) { speaking in
                        guard let speaking, !speaking.isEmpty else { return }
                        let idx = paragraphIndex(for: speaking)
                        if let idx, idx != highlightIndex {
                            highlightIndex = idx
                            lastVisibleParagraph = idx   // 朗读位置也是阅读位置
                            withAnimation {
                                proxy.scrollTo(idx, anchor: .center)
                            }
                        }
                    }
                    // 重进 / 重启 APP 后，滚回上次阅读的段落（不依赖是否曾点过播放）。
                    // onAppear 覆盖「loadText 先跑完」；onChange 覆盖「.task 稍晚才设置 restoreParagraph」。
                    // 两者都用完即置 nil，幂等，不会重复滚动。
                    .onAppear { restoreScrollIfNeeded(proxy: proxy) }
                    .onChange(of: restoreParagraph) { _ in restoreScrollIfNeeded(proxy: proxy) }
                    // 章节目录（在 ScrollViewReader 作用域内，才能用 proxy 跳转）
                    .sheet(isPresented: $showTOC) {
                        tocSheet(proxy: proxy)
                    }
                }
            }
        }
        // 整屏统一背景（深色模式黑底、浅色模式护眼色），段间不再露出系统底色
        .background(readingBackground.ignoresSafeArea())
        .navigationTitle(item.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if chromeVisible { readerToolbar } }
        // 听书模式：任意点击重置空闲计时显示工具栏；阅读模式：点击不唤出（仅长按3秒唤出）
        .simultaneousGesture(TapGesture().onEnded {
            if !readingMode { wakeBars() }
        })
        // 阅读模式：长按 3 秒（按住不滑动）唤出信息栏，显示 3 秒后自动收起
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 3)
                .onEnded { _ in
                    if readingMode { revealChrome(for: 3) }
                }
        )
        .overlay { feedbackOverlay }
        .alert(
            "解析失败",
            isPresented: Binding(
                get: { analysisErrorMessage != nil },
                set: { if !$0 { analysisErrorMessage = nil } }
            )
        ) {
            Button("好", role: .cancel) {}
        } message: {
            Text(analysisErrorMessage ?? "")
        }
        .alert(
            "解析状态",
            isPresented: Binding(
                get: { statusMessage != nil },
                set: { if !$0 { statusMessage = nil } }
            )
        ) {
            Button("好", role: .cancel) {}
        } message: {
            Text(statusMessage ?? "")
        }
        .sheet(isPresented: $showAnalysis) {
            if let binding = Binding($analysis) {
                AnalysisView(
                    analysis: binding,
                    blacklisted: docBlacklist,
                    whitelisted: docWhitelist,
                    voiceOverrides: voiceOverrides,
                    otherDocuments: store.documentsWithVoiceConfig(excluding: item.id),
                    rules: docRules,
                    onEdited: {
                        // 用户改名/删除角色后，把最新结果写回持久缓存（圆灯颜色不变）
                        if let a = analysis {
                            store.saveAnalysis(a, source: analysisSource ?? "local", for: item.id)
                        }
                    },
                    onListsChanged: { black, white in
                        docBlacklist = black
                        docWhitelist = white
                        store.saveNameLists(black: black, white: white, for: item.id)
                    },
                    onVoiceChanged: { assignments in
                        voiceOverrides = assignments
                        store.saveVoiceConfig(assignments, for: item.id)
                        // 立即生效：角色/旁白声音改动后，读完当前段即切到新声音（清掉后续预取重建）
                        applyVoiceConfig(refreshForPlaying: true)
                        showToast("声音配置已应用")
                    },
                    onImportConfig: { sourceDoc in
                        // 从其他文档导入人物配置：按角色称呼匹配，只影响当前文档
                        let cfg = store.loadVoiceConfig(for: sourceDoc.id)
                        var merged = voiceOverrides
                        if let a = analysis {
                            for role in a.roles {
                                if let v = cfg[role.canonicalName] {
                                    merged[role.canonicalName] = v
                                }
                            }
                        }
                        voiceOverrides = merged
                        store.saveVoiceConfig(merged, for: item.id)
                        showToast("已导入「\(sourceDoc.name)」的人物声音配置（仅对本文档生效）")
                    },
                    onRulesChanged: { rules in
                        docRules = rules
                        store.saveRules(rules, for: item.id)
                        player.customRules = rules   // 朗读中即时生效
                    }
                )
                // AnalysisView 新增了 @EnvironmentObject settings；sheet 内显式注入，避免环境对象未传播时崩溃
                .environmentObject(settings)
            }
        }
        .confirmationDialog(
            "选择解析方式",
            isPresented: $showModeDialog,
            titleVisibility: .visible
        ) {
            Button("本地解析（离线 · 快）") { runAnalysis(mode: .local) }
            Button("云端解析（更准 · 需网络与 API Key）") { runAnalysis(mode: .cloud) }
                .disabled(!(settings.cloudLLMEnabled && !settings.cloudLLMApiKey.isEmpty))
            Button("取消", role: .cancel) {}
        } message: {
            Text("云端解析未配置或失败时，将自动回退本地解析并提示原因。")
        }
        .task { loadText() }
        .onAppear {
            configurePlayer()
            if readingMode {
                // 阅读模式：隐藏播放条、信息显示 5 秒后收起、构建分页
                player.barsHidden = true
                showChrome = true
                revealChrome(for: 5)
                buildPageGroups()
            } else {
                wakeBars()   // 听书模式：进入阅读页开始 10 秒空闲计时
            }
            // 仅记录「当前显示的是哪本书的阅读页」，不再在这里改写 activeTitle——
            // 否则只是「看一眼」另一本在播的书，底部的播放条标题就会被改成这本书，
            // 造成「好像在读这本书」的错觉。activeTitle 只在真正起播本书时才设置。
            player.readingViewBookId = item.id.uuidString
            player.openTOCHandler = { showTOC = true }
            player.startPlaybackHandler = { idx in self.startPlayback(from: idx) }
        }
        .onReceive(player.$sessionEnded) { _ in
            // 用户点停止 / 全文读完：若此前有「仅显示未落盘」的目录跳转，
            // 此时把进度更新到显示的章节（而非刚停止播放的旧章节）。
            // 首次订阅会立即收到当前值，pendingDisplayParagraph 为 nil 时无副作用。
            if pendingDisplayParagraph != nil { saveProgressNow() }
        }
        .onChange(of: scenePhase) { phase in
            // 记录生命周期：区分「被系统杀掉（冷启动）」与「中断暂停（热恢复）」
            AppLogger.log("scenePhase=\(phase) isPlaying=\(player.isPlaying) idx=\(player.currentSegmentIndex)")
            if phase == .active {
                // 从后台回到前台：恢复预取 + 同步高亮，不自动恢复朗读
                // （之前 AVAudioSession 中断 .ended 里无条件 continueSpeaking 导致「重进又读」，已在 TTSPlayer 修正）
                player.setSceneActive(true)
                syncHighlightNow()
            } else if phase == .background {
                // 进后台：落盘进度；不 stop 播放器，让音频会话在后台继续（audio 后台模式）。
                // 关键（真机日志证实）：后台必须停止新合成——iOS CPU 节流把 VITS 推理拖到 20 秒/段，
                // 持续占用导致 App 被强杀，且合成结果因段早已读完而 100% 作废。
                // setSceneActive(false) 让后续预取只走系统声；已合成好的音频在 prepared 缓存里正常播。
                saveProgressNow()
                player.setSceneActive(false)
                // 关键：递增合成代次，让切后台瞬间已排队但未开始的合成任务跳过。
                // 真机日志证实这些残留任务在后台逐个跑 25-45 秒，是 App 被强杀的直接原因。
                OfflineTTSManager.shared.pauseSynthesis()
                OfflineTTSManager.shared.releaseIdleEngines(reason: "进入后台")
            } else {
                // inactive（临时失活，如控制中心上拉）：只落盘，不改合成状态
                saveProgressNow()
            }
        }
        .onDisappear {
            saveProgressNow()
            stopIdleTimer()   // 离开阅读页恢复工具栏（避免主界面播放条被隐藏）
            chromeTask?.cancel()
            chromeTask = nil
            openTask?.cancel()   // 离页取消后台加载，避免写回已销毁页面
            openTask = nil
            scrollSettleTask?.cancel()
            scrollSettleTask = nil
            player.onIndexChange = nil
            player.onCloudFallback = nil
            player.startPlaybackHandler = nil
            player.openTOCHandler = nil
            // 离开阅读页时清掉「当前显示的书」标记；仅当仍指向本书时才清，避免覆盖新页面的设置
            if player.readingViewBookId == item.id.uuidString { player.readingViewBookId = nil }
        }
    }

    // MARK: 工具栏与反馈浮层

    /// 阅读模式分页视图（独立方法，避免 body 表达式过大导致类型检查超时）
    @ViewBuilder
    private func pagedContentView() -> some View {
        TabView(selection: $currentPage) {
            ForEach(pageGroups.indices, id: \.self) { pageIdx in
                pagedPageView(pageIdx: pageIdx)
                    .tag(pageIdx)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .onChange(of: currentPage) { newPage in
            recordPagePosition(newPage)
        }
    }

    /// 单页内容
    @ViewBuilder
    private func pagedPageView(pageIdx: Int) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                ForEach(pageGroups[pageIdx], id: \.self) { idx in
                    ParagraphRow(text: paragraphs[idx],
                                 isHighlighted: false,
                                 index: idx,
                                 textColor: readingTextColor,
                                 onPlayFromHere: nil)
                }
            }
            .padding()
        }
    }

    /// 翻页后记录该页末段为阅读位置
    private func recordPagePosition(_ page: Int) {
        guard pageGroups.indices.contains(page), let last = pageGroups[page].last else { return }
        lastVisibleParagraph = last
        highlightIndex = last
        let seg = nearestSegmentIndex(forParagraph: last) ?? 0
        store.updateReadingPosition(documentId: item.id, paragraphIndex: last,
                                    segmentIndex: seg, analyzed: false)
    }

    /// 顶部/底部信息是否可见：听书模式沿用 10 秒空闲逻辑，阅读模式用长按唤出逻辑
    private var chromeVisible: Bool {
        readingMode ? showChrome : showBars
    }

    /// 阅读 / 听书模式二选一开关
    private var modeSwitch: some View {
        Picker("模式", selection: Binding(
            get: { readingMode },
            set: { setReadingMode($0) }
        )) {
            // readingMode: false=听书模式, true=阅读模式（与各处 if readingMode 分支一致）
            Text("听书模式").tag(false)
            Text("阅读模式").tag(true)
        }
        .pickerStyle(.segmented)
        .accessibilityLabel("模式切换")
    }

    @ToolbarContentBuilder
    private var readerToolbar: some ToolbarContent {
        // 章节目录：不依赖是否正在播放——纯阅读时也能打开选章
        ToolbarItem(placement: .navigationBarLeading) {
            Button { showTOC = true } label: {
                Label("目录", systemImage: "list.bullet")
            }
            .disabled(chapterList.isEmpty)
            .accessibilityLabel("目录")
        }
        // 上一章 / 下一章：阅读与播放通用跳转
        ToolbarItem(placement: .navigationBarLeading) {
            HStack(spacing: 4) {
                Button { jumpChapter(delta: -1) } label: {
                    Image(systemName: "chevron.left.2")
                }
                .disabled(!canJumpChapter(-1))
                .accessibilityLabel("上一章")
                Button { jumpChapter(delta: 1) } label: {
                    Image(systemName: "chevron.right.2")
                }
                .disabled(!canJumpChapter(1))
                .accessibilityLabel("下一章")
            }
        }
        // 阅读模式：翻页模式设置（连续滚动 / 按屏分页）
        if readingMode {
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Button {
                        pagedMode = false
                        pageGroups = []
                    } label: {
                        Label("不分页（上下滑动）", systemImage: pagedMode ? "" : "checkmark")
                    }
                    Button {
                        pagedMode = true
                        buildPageGroups()
                    } label: {
                        Label("分页（左右翻页）", systemImage: pagedMode ? "checkmark" : "")
                    }
                } label: {
                    Image(systemName: "book.pages")
                }
                .accessibilityLabel("翻页模式设置")
            }
        } else {
            // 听书模式：播放与解析相关按钮（保持原样）
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    playFromCurrentPage()
                } label: {
                    Label("从当前页听", systemImage: "playpause.circle")
                }
                .disabled(text.isEmpty)
                .accessibilityLabel("从当前页听")
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("整体解析") { showModeDialog = true }
                    .disabled(isAnalyzing || text.isEmpty)
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    statusMessage = statusText
                } label: {
                    Circle()
                        .fill(lampColor)
                        .frame(width: 9, height: 9)
                }
                .accessibilityLabel("解析状态指示灯")
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Button("解析结果") { showAnalysis = true }
                    .disabled(analysis == nil)
            }
        }
    }

    @ViewBuilder
    private var feedbackOverlay: some View {
        // 规范：解析耗时可能超过 1 秒 → 全屏进度框（可取消）；静默回退/成功提示 → 轻提示；失败 → Alert
        if isAnalyzing {
            BusyHUD(title: "正在解析人物与情绪，请稍候…", onCancel: {
                analysisTask?.cancel()
                isAnalyzing = false
            })
        } else if let toast {
            ToastView(text: toast, isErrorStyle: true)
        }
    }


    // MARK: 数据加载

    private func loadText() {
        guard let t = store.text(for: item) else {
            isOpening = false
            return
        }
        // 重活（14 万块分块 + 段落映射 + 章节检测）放后台线程计算，主线程在此期间
        // 已经渲染出"正在打开…"反馈，不会点击后毫无反应。
        openTask?.cancel()
        let docId = item.id
        let mode = readingMode
        let paged = pagedMode
        openTask = Task.detached(priority: .userInitiated) {
            // 1) 纯计算：拆段 / 分块 / 段落→块映射 / 章节目录（不捕获 self，仅捕获 Sendable 值）
            let paras = t.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            let chunks = TextChunker().chunk(t)
            let mapping = ReadingView.buildParagraphToChunkMap(chunks: chunks, paragraphs: paras)
            let chapters = ReadingView.detectChapters(in: paras)
            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard !Task.isCancelled else { return }
                self.text = t
                self.paragraphs = paras
                self.plainChunksCache = chunks
                self.paragraphToChunk = mapping
                self.chapterList = chapters
                // 2) 轻量磁盘读取 + 主线程状态装配（store/player 都是 MainActor）
                if let cached = self.store.loadAnalysis(for: docId) {
                    self.analysis = cached.result
                    self.analysisSource = cached.source
                }
                self.voiceOverrides = self.store.loadVoiceConfig(for: docId)
                let lists = self.store.loadNameLists(for: docId)
                self.docBlacklist = lists.black
                self.docWhitelist = lists.white
                self.docRules = self.store.loadRules(for: docId)
                self.player.customRules = self.docRules
                // 阅读模式且分页：段落就绪后构建页分组
                if mode && paged { self.buildPageGroups() }
                // 重进时滚回上次阅读段落
                let progressSnapshot = self.currentProgress
                self.entryProgress = progressSnapshot
                if let p = progressSnapshot {
                    if let para = p.paragraphIndex, paras.indices.contains(para) {
                        self.restoreParagraph = para
                    } else if let para = self.paragraphForSegmentIndex(p.segmentIndex, analyzed: p.analyzed),
                              paras.indices.contains(para) {
                        self.restoreParagraph = para
                    }
                }
                self.syncHighlightNow()
                self.isOpening = false
            }
        }
    }

    /// 一次性构建「段落索引 → 该段首个朗读分块索引」映射（O(块数 + 段落数)）。
    /// TextChunker 逐段切块、绝不跨段合并，故块顺序与段落顺序一致；用单调指针把每个块
    /// 归入其所属段落（取块文本前缀在段落中查找），得到每个段落的起始块。
    /// 结果使跳章定位从 O(块数×段落数) 降为 O(1) 查表。
    static func buildParagraphToChunkMap(chunks: [String], paragraphs: [String]) -> [Int] {
        var map = [Int](repeating: -1, count: paragraphs.count)
        var paraCursor = 0                    // 单调递增：块按段落顺序排列
        for (i, raw) in chunks.enumerated() {
            let c = raw.hasSuffix(TextChunker.paragraphBreakMarker)
                ? String(raw.dropLast()) : raw
            let key = String(c.trimmingCharacters(in: .whitespacesAndNewlines).prefix(8))
            if key.isEmpty { continue }
            // 从当前段落指针向后找（单调，不回头），最多探测后续若干段，避免退化
            var found = -1
            var probe = paraCursor
            let upper = min(paragraphs.count, probe + 32)
            while probe < upper {
                if paragraphs[probe].contains(key) { found = probe; break }
                probe += 1
            }
            if found < 0 {
                // 前缀匹配失败：用当前段落归属，避免扫描全文
                found = min(paraCursor, paragraphs.count - 1)
            } else {
                paraCursor = found
            }
            if found >= 0, map[found] < 0 { map[found] = i }
        }
        // 填补空洞：某段未匹配到块时，取其下一段的起始块（保证章节起点不倒退）
        var next = chunks.count
        for i in stride(from: map.count - 1, through: 0, by: -1) {
            if map[i] < 0 { map[i] = min(next, chunks.count - 1) }
            else { next = map[i] }
        }
        return map
    }

    /// 章节检测：短段落且以「第X章/回/卷/节」开头
    static func detectChapters(in paragraphs: [String]) -> [(index: Int, title: String)] {
        guard let re = try? NSRegularExpression(pattern: "^第[一二三四五六七八九十百千0-9]+[章回卷节]") else { return [] }
        var out: [(Int, String)] = []
        for (idx, p) in paragraphs.enumerated() {
            guard p.count <= 40 else { continue }
            let ns = p as NSString
            if re.firstMatch(in: p, range: NSRange(location: 0, length: ns.length)) != nil {
                out.append((idx, p))
            }
        }
        return out
    }

    // MARK: 章节目录

    /// 滚回上次阅读段落（重进 / 重启后）。用完即清空，保证只恢复一次。
    private func restoreScrollIfNeeded(proxy: ScrollViewProxy) {
        guard let target = restoreParagraph,
              paragraphs.indices.contains(target) else { return }
        let t = target
        highlightIndex = t
        lastVisibleParagraph = t
        restoreParagraph = nil
        // 延迟一拍，等 LazyVStack 完成布局，确保远处 id 可被 scrollTo 命中
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 80_000_000)
            withAnimation { proxy.scrollTo(t, anchor: .top) }
        }
    }

    /// 当前朗读/阅读位置所在章节（段落索引）。无高亮时取上次可见段落，再退回第一章。
    private var currentChapterParagraph: Int? {
        let h = highlightIndex ?? lastVisibleParagraph ?? 0
        return chapterList.filter { $0.index <= h }.last?.index ?? chapterList.first?.index
    }

    /// 当前章在 chapterList 中的下标
    private var currentChapterListIndex: Int? {
        guard let para = currentChapterParagraph else { return nil }
        return chapterList.firstIndex { $0.index == para }
    }

    private func canJumpChapter(_ delta: Int) -> Bool {
        guard let i = currentChapterListIndex else { return false }
        return chapterList.indices.contains(i + delta)
    }

    /// 上一章/下一章：跳转阅读位置；若正在朗读，同步从新章节起播。
    private func jumpChapter(delta: Int) {
        guard let i = currentChapterListIndex,
              chapterList.indices.contains(i + delta) else { return }
        let ch = chapterList[i + delta]
        highlightIndex = ch.index
        lastVisibleParagraph = ch.index
        let seg = nearestSegmentIndex(forParagraph: ch.index) ?? 0
        store.updateReadingPosition(documentId: item.id,
                                    paragraphIndex: ch.index,
                                    segmentIndex: seg,
                                    analyzed: player.useAnalyzedPlayback)
        if player.isPlaying {
            pendingStart = seg
            // 显式锁定起播模式：seg 是按当前播放模式算出的段索引，
            // 若起播时被进度里的 analyzed 覆盖，索引体系错位 → 跳到错误章节/卡住。
            pendingStartAnalyzed = player.useAnalyzedPlayback
            player.requestStartPlayback(from: seg)
        }
        showToast("已跳转到「\(ch.title)」")
    }

    /// 章节目录 sheet（在 ScrollViewReader 作用域内构建，tap 才能滚动定位）
    private func tocSheet(proxy: ScrollViewProxy) -> some View {
        NavigationStack {
            ScrollViewReader { tocProxy in
            List {
                if chapterList.isEmpty {
                    Text("未检测到章节标记（形如「第X章 …」的独立段落）。")
                        .foregroundColor(.secondary)
                }
                ForEach(chapterList, id: \.index) { ch in
                    HStack(spacing: 10) {
                        Text(ch.title)
                            .lineLimit(1)
                            .foregroundColor(currentChapterParagraph == ch.index ? .accentColor : .primary)
                        if currentChapterParagraph == ch.index {
                            Text("当前")
                                .font(.caption2)
                                .foregroundColor(.accentColor)
                        }
                        Spacer()
                        // 从本章开始朗读：把章节段落映射为朗读分段起点，并立即开始播放
                        // 阅读模式下不显示播放按钮（纯阅读，只有章节跳转）
                        if !readingMode {
                        Button {
                            showTOC = false
                            // 右侧 ▶︎：播放与显示同时跳转到本章
                            withAnimation { proxy.scrollTo(ch.index, anchor: .top) }
                            highlightIndex = ch.index
                            lastVisibleParagraph = ch.index
                            pendingDisplayParagraph = nil   // 显示与播放已同步，无需延后落盘
                            if let seg = nearestSegmentIndex(forParagraph: ch.index) {
                                // 进度记忆立即更新到跳转处（段索引+显示段落一起落盘）
                                store.updateReadingPosition(documentId: item.id,
                                                            paragraphIndex: ch.index,
                                                            segmentIndex: seg,
                                                            analyzed: player.useAnalyzedPlayback)
                                pendingStart = seg
                                pendingStartAnalyzed = player.useAnalyzedPlayback
                                // 直接本地起播，不绕全局 handler——避免 handler 未注入时"点播放没反应"，
                                // 也走 startPlayback 内统一的掐断旧音/重建流水线逻辑。
                                startPlayback(from: seg)
                                showToast("正在从「\(ch.title)」开始朗读")
                            }
                        } label: {
                            Image(systemName: "play.circle")
                                .foregroundColor(.accentColor)
                        }
                        .buttonStyle(.borderless)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture {
                        // 左侧章节文字：只跳转「显示」，播放内容保持不变。
                        showTOC = false
                        highlightIndex = ch.index
                        lastVisibleParagraph = ch.index
                        withAnimation {
                            proxy.scrollTo(ch.index, anchor: .top)
                        }
                        // 未朗读：立即落盘阅读位置，为下次续读定位。
                        // 朗读中：只记录显示跳转，不打断播放也不写盘；
                        //   待停止播放 / 切后台 / 异常退出时由 saveProgressNow 落盘到此处。
                        if player.isPlaying {
                            pendingDisplayParagraph = ch.index
                        } else {
                            pendingDisplayParagraph = nil
                            let seg = nearestSegmentIndex(forParagraph: ch.index) ?? 0
                            store.updateReadingPosition(documentId: item.id,
                                                        paragraphIndex: ch.index,
                                                        segmentIndex: seg,
                                                        analyzed: player.useAnalyzedPlayback)
                        }
                        showToast("已定位到「\(ch.title)」")
                    }
                }
            }
            .onAppear {
                // 打开目录即定位到当前章节，而不是每次都显示第一章
                if let cur = currentChapterParagraph {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                        withAnimation { tocProxy.scrollTo(cur, anchor: .center) }
                    }
                }
            }
            .navigationTitle("目录（\(chapterList.count) 章）")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("关闭") { showTOC = false }
                }
            }
            }   // ScrollViewReader
        }
    }

    /// 找到「从目标段落开始朗读」的朗读分段索引：按顺序把分段映射到段落，第一个落在目标段落之后的分段即为起点。
    private func nearestSegmentIndex(forParagraph target: Int) -> Int? {
        guard !text.isEmpty else { return nil }
        // 分声模式：段数远少于普通分块，用缓存表 + 单调前缀匹配（避免每次重建）
        if player.useAnalyzedPlayback, let a = analysis, !a.segments.isEmpty {
            return nearestIndexByPrefix(in: a.segments.map { $0.text }, target: target)
        }
        // 普通模式：直接查 loadText 时构建的映射表，O(1)，杜绝每次跳章对 14 万块全文扫描
        guard paragraphToChunk.indices.contains(target) else {
            return plainChunksCache.isEmpty ? nil : plainChunksCache.count - 1
        }
        return paragraphToChunk[target]
    }

    /// 分声模式的段索引定位（段数少）：单调指针 + 前缀匹配，避免全文重复扫描。
    private func nearestIndexByPrefix(in chunks: [String], target: Int) -> Int? {
        guard !chunks.isEmpty else { return nil }
        var paraCursor = 0
        var lastValid = 0
        for (i, raw) in chunks.enumerated() {
            let c = raw.hasSuffix(TextChunker.paragraphBreakMarker) ? String(raw.dropLast()) : raw
            let key = String(c.trimmingCharacters(in: .whitespacesAndNewlines).prefix(8))
            if key.isEmpty { continue }
            var found = -1
            var probe = paraCursor
            let upper = min(paragraphs.count, probe + 32)
            while probe < upper {
                if paragraphs[probe].contains(key) { found = probe; break }
                probe += 1
            }
            if found >= 0 {
                paraCursor = found
                if found >= target { return i }
                lastValid = i
            }
        }
        return lastValid
    }

    /// 旧档只有朗读分段索引、没有阅读段落索引：按保存时的分声模式取对应分段文本，反查所在段落。
    private func paragraphForSegmentIndex(_ idx: Int, analyzed: Bool) -> Int? {
        guard idx >= 0 else { return nil }
        let texts: [String]
        if analyzed, let a = analysis, !a.segments.isEmpty {
            texts = a.segments.map { $0.text }
        } else {
            texts = plainChunksCache   // 用缓存，避免 14 万块重复分块
        }
        guard texts.indices.contains(idx) else { return nil }
        let key = String(texts[idx].trimmingCharacters(in: .whitespacesAndNewlines).prefix(12))
        guard !key.isEmpty else { return nil }
        return paragraphs.firstIndex { $0.contains(key) }
    }

    // MARK: 朗读高亮

    /// 找到当前朗读文本所在的段落：先查缓存，未命中则从上次位置向后找（朗读是顺序推进的），失败再从头找。
    /// 找到后写入缓存：同一段文本永远映射到同一段落，避免重复扫描与高亮来回跳动。
    private func paragraphIndex(for speaking: String) -> Int? {
        let key = String(speaking.trimmingCharacters(in: .whitespacesAndNewlines).prefix(12))
        guard !key.isEmpty else { return nil }
        if let cached = segmentToParagraph[key] { return cached }
        var found: Int? = nil
        if let last = highlightIndex, paragraphs.indices.contains(last), paragraphs[last].contains(key) {
            found = last
        }
        if found == nil {
            let start = (highlightIndex ?? -1) + 1
            if start < paragraphs.count,
               let i = paragraphs[start...].firstIndex(where: { $0.contains(key) }) {
                found = i
            }
        }
        if found == nil {
            found = paragraphs.firstIndex(where: { $0.contains(key) })
        }
        if let f = found { segmentToParagraph[key] = f }
        return found
    }

    /// 回到前台 / 界面恢复时立即同步高亮到当前朗读位置（不等下一次段落切换事件）。
    private func syncHighlightNow() {
        guard let speaking = player.nowSpeakingText, !speaking.isEmpty else { return }
        if let idx = paragraphIndex(for: speaking) {
            highlightIndex = idx
        }
    }

    // MARK: 解析状态灯

    private var lampColor: Color {
        guard analysis != nil else { return Color.gray }
        return analysisSource == "cloud" ? Color.green : Color.blue
    }
    private var statusText: String {
        guard analysis != nil else { return "未解析：点击「整体解析」开始分析人物与情绪。" }
        return analysisSource == "cloud" ? "云端解析成功" : "本地解析成功"
    }

    // MARK: 播放器接线（进度记忆 + 云端 TTS）

    /// 构建角色声音槽（仅分声开启时调用，避免普通朗读做无用的角色分读计算）。
    private func buildRoleSlotVoices() -> [String: (packId: String, sid: Int32)] {
        var slots: [String: (packId: String, sid: Int32)] = [:]
        let protagonists = (analysis?.roles ?? []).filter { $0.identity == .protagonist }
        let supporting = (analysis?.roles ?? []).filter { $0.identity == .supporting }
        func add(_ roleIndex: Int, _ roles: [CharacterRole], _ pack: String, _ sid: Int) {
            guard !pack.isEmpty, roles.indices.contains(roleIndex),
                  OfflineTTSManager.shared.isInstalled(pack) else { return }
            slots[roles[roleIndex].id] = (pack, Int32(sid))
        }
        add(0, protagonists, settings.protagonist1PackId, settings.protagonist1SID)
        add(1, protagonists, settings.protagonist2PackId, settings.protagonist2SID)
        add(0, supporting, settings.supporting1PackId, settings.supporting1SID)
        add(1, supporting, settings.supporting2PackId, settings.supporting2SID)
        return slots
    }

    private func configurePlayer() {
        // 进度回调：节流 3 秒保存一次，避免频繁写盘。
        // 朗读段索引与阅读段落索引一起落盘，保证两条链路始终一致。
        player.onIndexChange = { idx, analyzed in
            if Date().timeIntervalSince(lastSaveAt) > 3 {
                lastSaveAt = Date()
                store.updateProgress(documentId: item.id, segmentIndex: idx, analyzed: analyzed,
                                     paragraphIndex: lastVisibleParagraph ?? highlightIndex)
            }
        }
        // 云端 TTS 注入（未启用/未配置时返回 nil → 播放器自动用本地合成）
        player.cloudProvider = { text in
            guard settings.cloudTTSEnabled else { return nil }
            let client = CloudTTS(endpoint: settings.cloudTTSEndpoint,
                                  apiKey: settings.cloudTTSApiKey,
                                  model: settings.cloudTTSModel,
                                  voice: settings.cloudTTSVoice)
            guard client.isConfigured else { return nil }
            return try? await client.synthesize(text)
        }
        // 手工指定离线包的合成通道：闭包只接收值类型参数，不捕获 player/settings。
        // 具体由 TTSPlayer.buildPrepared 在 @MainActor 上下文按角色查表后调用。
        player.manualOfflineSynth = { text, packId, sid, speed in
            guard OfflineTTSManager.shared.isInstalled(packId) else { return nil }
            return await OfflineTTSManager.shared.synthesizeWithPack(
                text: text, packId: packId, sid: sid, speed: speed)
        }
        // 主角/配角声音槽 → characterId 映射。按角色重要度(identity)取前2主角、前2配角，
        // 关联设置页里全局配置的 4 个声音；优先级低于角色面板手选(manualOfflinePacks)。
        // 分声关闭时不做任何角色分读映射（省 CPU/内存），直接清空槽位。
        var slotVoices: [String: (packId: String, sid: Int32)] = [:]
        if player.useAnalyzedPlayback {
            slotVoices = buildRoleSlotVoices()
        }
        player.roleSlotVoices = slotVoices

        // 离线语音包注入（优先于云端）：按角色性别池轮转分配——不同角色配不同声音
        player.offlineProvider = { text, gender, characterId in
            guard settings.offlineTTSEnabled else { return nil }
            let speed = player.rate
            // 旁白（characterId 为空）：优先本书在角色界面里设置的旁白声，其次全局系统设置。
            if characterId.isEmpty {
                let bookNar = OfflineTTSManager.shared.bookNarration
                let globalPack = settings.narrationOfflinePackId
                if let bn = bookNar, OfflineTTSManager.shared.isInstalled(bn.packId) {
                    return await OfflineTTSManager.shared.synthesizeWithPack(
                        text: text, packId: bn.packId, sid: bn.sid, speed: speed)
                }
                if !globalPack.isEmpty, OfflineTTSManager.shared.isInstalled(globalPack) {
                    return await OfflineTTSManager.shared.synthesizeWithPack(
                        text: text, packId: globalPack,
                        sid: Int32(settings.narrationOfflineSID), speed: speed)
                }
            }
            // 主角/配角声音槽：命中则用指定音色（已按 characterId 映射好）
            if !characterId.isEmpty, let slot = player.roleSlotVoices[characterId] {
                return await OfflineTTSManager.shared.synthesizeWithPack(
                    text: text, packId: slot.packId, sid: slot.sid, speed: speed)
            }
            let maleSIDs = settings.offlineTTSMaleSIDs
                .split(separator: ",").compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
            let femaleSIDs = settings.offlineTTSFemaleSIDs
                .split(separator: ",").compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
            return await OfflineTTSManager.shared.synthesizeForCharacter(
                text: text, characterId: characterId, gender: gender,
                packGenders: settings.offlinePackGenders,
                maleSIDs: maleSIDs, femaleSIDs: femaleSIDs, speed: speed)
        }
        player.autoVoiceSwitch = settings.autoVoiceSwitch
        // 段落/章节停顿（设置页可调；改动后从下一次起播生效）
        player.paragraphPause = settings.paragraphPause
        player.chapterPause = settings.chapterPause
        // 云端合成失败自动回退本地时，给用户一个明确提示（不再静默）
        player.onCloudFallback = {
            showToast("云端语音合成失败，本段已改用本地朗读")
        }
    }

    private func saveProgressNow() {
        // 左侧目录文字跳转（只显示、未落盘）优先：停止播放 / 切后台 / 离开页面时，
        // 把进度更新到用户最后「显示的章节」，而不是仍在播放的旧章节。
        if let displayPara = pendingDisplayParagraph {
            let seg = nearestSegmentIndex(forParagraph: displayPara) ?? currentProgress?.segmentIndex ?? 0
            store.updateReadingPosition(documentId: item.id, paragraphIndex: displayPara,
                                        segmentIndex: seg, analyzed: player.useAnalyzedPlayback)
            pendingDisplayParagraph = nil
            return
        }
        let idx = player.currentSegmentIndex
        let para = lastVisibleParagraph ?? highlightIndex
        if idx >= 0 {
            // 朗读中：朗读段索引为准，同时带上阅读段落
            store.updateProgress(documentId: item.id, segmentIndex: idx,
                                 analyzed: player.useAnalyzedPlayback, paragraphIndex: para)
        } else if let para {
            // 纯阅读 / 停止后从未朗读：朗读段索引是 -1，也必须把阅读位置落盘。
            // 已有朗读断点时保留原 segmentIndex / analyzed，只更新段落索引。
            let prev = currentProgress
            let seg = prev?.segmentIndex ?? (nearestSegmentIndex(forParagraph: para) ?? 0)
            let analyzed = prev?.analyzed ?? player.useAnalyzedPlayback
            store.updateReadingPosition(documentId: item.id, paragraphIndex: para,
                                        segmentIndex: seg, analyzed: analyzed)
        }
    }

    // MARK: 播放（全局播放条 / 锁屏控件共用）

    /// 从当前阅读所在段落开始朗读。优先用最近可见段落（手动滚动/朗读位置都会被记录），
    /// 再映射到当前分段体系（普通分块 or 分声段）的段索引；映射失败则从 0 起播。
    /// 长按正文「从此处开始播放」：从该段落映射的朗读分段起播
    private func playFromParagraph(_ para: Int) {
        highlightIndex = para
        lastVisibleParagraph = para
        let seg = nearestSegmentIndex(forParagraph: para) ?? 0
        pendingStartAnalyzed = player.useAnalyzedPlayback
        pendingStart = seg
        startPlayback(from: seg)
        showToast("从此处开始朗读")
    }

    private func playFromCurrentPage() {
        let para = highlightIndex ?? lastVisibleParagraph ?? 0
        let seg = nearestSegmentIndex(forParagraph: para) ?? 0
        // 显式起点：按当前是否启用分声来定模式，不沿用旧进度里保存的模式
        pendingStartAnalyzed = player.useAnalyzedPlayback
        pendingStart = seg
        startPlayback(from: seg)
        showToast("从当前页（第 \(para + 1) 段）开始朗读")
    }

    /// 把本书旁白声音配置即时注入离线合成器。
    /// 支持三类编码：preset:<id> / 离线包编码 VoiceChoice / 系统声 identifier（后者回退为 nil=跟随系统）。
    /// 起播时与 AnalysisView「应用」时都会调用，保证改完立刻生效、不必停播重起。
    private func applyBookNarration() {
        guard let nar = voiceOverrides[VoicePresetProvider.narrationVoiceKey] else {
            OfflineTTSManager.shared.setBookNarration(nil)
            return
        }
        if let preset = VoicePresetProvider.byEncoded(nar) {
            OfflineTTSManager.shared.setBookNarration((preset.packId, preset.sid))
        } else if let offline = VoiceChoice.decode(nar) {
            OfflineTTSManager.shared.setBookNarration((offline.packId, offline.sid))
        } else {
            OfflineTTSManager.shared.setBookNarration(nil)
        }
    }

    /// 把当前 voiceOverrides 应用到播放器/离线引擎（角色声音 + 旁白 + 音高）。
    /// 起播时与「应用」按钮共用；应用时若正在播放，会重建当前段之后的预取，实现「读完当前段即生效」。
    private func applyVoiceConfig(refreshForPlaying: Bool = false) {
        guard let a = analysis else { return }
        // 角色称呼 → 声音选择，拆成离线包 / 系统声两条通道
        var manualOffline: [String: (packId: String, sid: Int32)] = [:]
        var manualSystem: Set<String> = []
        for role in a.roles {
            guard let choice = voiceOverrides[role.canonicalName] else { continue }
            if let preset = VoicePresetProvider.byEncoded(choice) {
                manualOffline[role.id] = (preset.packId, preset.sid)
            } else if let offline = VoiceChoice.decode(choice) {
                manualOffline[role.id] = offline
            } else if let v = AVSpeechSynthesisVoice(identifier: choice), TTSPlayer.isAllowedSystemVoice(v) {
                manualSystem.insert(role.id)
            }
        }
        player.manualOfflinePacks = manualOffline
        player.manualSystemVoiceIds = manualSystem

        // 不重复音色分配：按台词频次降序（主角先）占用不同音色
        var freq: [String: Int] = [:]
        for seg in a.segments { if let cid = seg.characterId { freq[cid, default: 0] += 1 } }
        let ordered = a.roles.sorted { l, r in
            if l.identity != r.identity {
                if l.identity == .protagonist { return true }
                if r.identity == .protagonist { return false }
            }
            return (freq[l.id] ?? 0) > (freq[r.id] ?? 0)
        }.map { (id: $0.id, gender: $0.gender, age: $0.age) }
        var overridesById: [String: String] = [:]
        for role in a.roles {
            if let choice = voiceOverrides[role.canonicalName] { overridesById[role.id] = choice }
        }
        OfflineTTSManager.shared.applyDistinctAssignments(orderedRoles: ordered, overrides: overridesById)
        applyBookNarration()

        let assign = TTSPlayer.assignVoicesAndPitches(roles: a.roles)
        var map: [String: AVSpeechSynthesisVoice] = [:]
        var pitches: [String: Float] = [:]
        for role in a.roles {
            if let identifier = voiceOverrides[role.canonicalName],
               let v = AVSpeechSynthesisVoice(identifier: identifier),
               TTSPlayer.isAllowedSystemVoice(v) {
                map[role.id] = v
                pitches[role.id] = 1.0
            } else {
                map[role.id] = assign.voices[role.id]
                pitches[role.id] = assign.pitches[role.id] ?? 1.0
            }
        }
        var genders: [String: Gender] = [:]
        for role in a.roles { genders[role.id] = role.gender }
        player.setRoleGenders(genders)
        player.setRoleVoices(map)
        player.setRolePitches(pitches)
        if refreshForPlaying { player.refreshVoiceForUpcoming() }
    }

    /// 组装声音并从指定段索引开始朗读（全局播放条的「播放/继续」、锁屏控件、目录 ▶︎ 从本章朗读 共用）。
    /// 关键：断点续读必须按「保存时的分声模式」还原分段体系，否则普通分块索引会被套到分声段上（或反之），位置错乱。
    private func startPlayback(from index: Int? = nil) {
        // 进入 App 立刻点播放时文本可能还在后台加载中（.task loadText）。
        // 若正在打开则不要重复启动加载任务，直接提示稍候，避免打断后台分块计算。
        if text.isEmpty {
            if isOpening {
                showToast("正在打开小说，请稍候再点播放")
                return
            }
            loadText()   // 非加载中却为空：兜底补一次
        }
        guard !text.isEmpty else {
            showToast("正在载入小说，请稍候再点播放")
            return
        }
        player.rate = settings.defaultRate
        player.autoVoiceSwitch = settings.autoVoiceSwitch

        let defaultVoice = resolveVoice(settings.defaultVoiceIdentifier)
            ?? TTSPlayer.pickVoice(preferGender: .neutral)
        player.setDefaultVoice(defaultVoice)
        player.setLanguageVoices(languageVoices(defaultVoice: defaultVoice))

        // 每次起播都重建手工指定映射，避免换文档/关闭分声后残留上一本的配置
        player.manualOfflinePacks = [:]
        player.manualSystemVoiceIds = []

        let saved = currentProgress
        // 角色分读已移除：所有朗读统一走普通分块（playPlain），不再按分声段体系起播。
        player.useAnalyzedPlayback = false
        pendingStartAnalyzed = nil
        let canAnalyze = false
        // 用 loadText 时构建的分块缓存，避免每次起播对 14 万块大书重复分块
        let chunks: [String] = plainChunksCache
        let total = chunks.count
        guard total > 0 else {
            showToast("无法开始朗读：没有可用内容")
            return
        }

        // 是否为用户显式指定的起点（目录 ▶︎ / 上一章 / 下一章）。
        // 这类起点已按「当前模式」算好段索引，绝不能被下面的进度重映射覆盖。
        let hasExplicitStart = (index != nil) || (pendingStart != nil)
        let base = index ?? pendingStart ?? saved?.segmentIndex ?? 0
        var start = base
        // 仅在「无显式起点」（断点续播 / Banner 续读）时，才在模式不一致时做重映射：
        // 旧档存的是分声段索引，但重进后解析缓存暂不可用 → 用阅读段落重新映射，
        // 避免把另一套体系的索引直接套过来导致「跳到书尾/开头」。
        // 显式起点跳转若也重映射，会把用户选的章节起点覆盖成 saved 的阅读位置
        // （表现为「播放的不是选择的章节」），故必须排除。
        if !hasExplicitStart, let s = saved, s.analyzed != canAnalyze,
           let para = s.paragraphIndex,
           let mapped = nearestSegmentIndex(forParagraph: para) {
            start = mapped
        }
        start = max(0, min(start, total - 1))   // 索引范围校验，杜绝越界被静默钳到末尾
        AppLogger.log("startPlayback start=\(start) total=\(total) analyzed=\(canAnalyze) explicit=\(hasExplicitStart) base=\(base)")

        // 真正起播本书时才更新「当前在朗读的标题 / 文档 id」——
        // 这样底部控制条只在本书确实是当前朗读对象时才显示完整控制，
        // 否则（别的书在播、只是切进来看一眼）只显示「播放本书」。
        player.activeTitle = item.name
        player.currentDocumentId = item.id.uuidString
        // 播放条上方显示当前章节
        var startSegText: String? = nil
        if canAnalyze, let a = analysis, start < a.segments.count { startSegText = a.segments[start].text }
        else if !canAnalyze, start < chunks.count { startSegText = chunks[start] }
        player.activeChapter = ChapterLocator.describe(segmentText: startSegText, fullText: text)

        let cloud = cloudEnabled

        if canAnalyze, let a = analysis {
            applyVoiceConfig()
            player.playSegments(a.segments, startIndex: start, cloud: cloud)
        } else {
            player.playPlain(chunks, startIndex: start, cloud: cloud)
        }
        pendingStart = nil            // 起点只生效一次
        pendingStartAnalyzed = nil
    }

    private func resolveVoice(_ identifier: String?) -> AVSpeechSynthesisVoice? {
        guard let v = identifier.flatMap({ AVSpeechSynthesisVoice(identifier: $0) }) else { return nil }
        // 白名单：旧配置里存过的其它 zh-CN 系统声 identifier 一律忽略（念中文口音生硬），
        // 调用方会经 ?? 链回落到 Tingting。
        guard TTSPlayer.isAllowedSystemVoice(v) else { return nil }
        return v
    }

    /// 简体/繁体/英文三语声音映射（v1 由用户在设置页手动选声）
    private func languageVoices(defaultVoice: AVSpeechSynthesisVoice?) -> [ScriptLanguage: AVSpeechSynthesisVoice] {
        var map: [ScriptLanguage: AVSpeechSynthesisVoice] = [:]
        if let v = resolveVoice(settings.voiceZhHans) ?? defaultVoice ?? TTSPlayer.pickVoice(language: "zh-CN") {
            map[.zhHans] = v
        }
        if let v = resolveVoice(settings.voiceZhHant) ?? TTSPlayer.pickVoice(language: "zh-TW") {
            map[.zhHant] = v
        }
        if let v = resolveVoice(settings.voiceEn) ?? TTSPlayer.pickVoice(language: "en-US") {
            map[.english] = v
        }
        return map
    }

    private var cloudEnabled: Bool {
        settings.cloudTTSEnabled && !settings.cloudTTSApiKey.isEmpty
    }

    // MARK: 轻提示

    /// 解析设置页的人名过滤名单（逗号/顿号/空格/换行分隔）
    private var userBlocklist: Set<String> {
        Set(settings.nameBlocklist
            .split(whereSeparator: { "，,、 ;；\n\r\t".contains($0) })
            .map(String.init)
            .filter { !$0.isEmpty })
    }

    private func showToast(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            if !Task.isCancelled { toast = nil }
        }
    }

    // MARK: 整体解析

    private enum AnalysisMode { case local, cloud }

    private func runAnalysis(mode: AnalysisMode) {
        isAnalyzing = true
        let src = text
        let useCloud = (mode == .cloud) && settings.cloudLLMEnabled && !settings.cloudLLMApiKey.isEmpty
        let apiKey = settings.cloudLLMApiKey
        let endpoint = settings.cloudLLMEndpoint
        let model = settings.cloudLLMModel
        let combinedBlocklist = userBlocklist.union(docBlacklist)
        let combinedWhitelist = Set(docWhitelist)
        analysisTask = Task {
            var result: AnalysisResult?
            var cloudFailed = false
            var cloudError = ""
            if useCloud {
                do {
                    // 优先云端（更准）；失败回退本地并提示原因
                    result = try await CloudAnalyzer().analyze(src, apiKey: apiKey,
                                                               baseURL: endpoint, model: model)
                } catch {
                    cloudFailed = true
                    cloudError = error.localizedDescription
                }
            }
            if result == nil {
                let blocklist = combinedBlocklist
                let allowlist = combinedWhitelist
                result = await Task.detached(priority: .userInitiated) {
                    JiebaStyleAnalyzer().analyze(src, userStopwords: blocklist, userWhitelist: allowlist)
                }.value
            }
            guard !Task.isCancelled else { return }
            guard let res = result else {
                isAnalyzing = false
                analysisErrorMessage = "解析失败：本地解析与云端解析均未成功。请检查网络连接，或到设置页确认端点 / API Key / 模型是否正确后重试。"
                return
            }
            analysis = res
            analysisSource = (useCloud && !cloudFailed) ? "cloud" : "local"
            player.useAnalyzedPlayback = true
            settings.useAnalyzedPlayback = true   // 用户主动解析视为选择分声，写入偏好
            isAnalyzing = false
            // 解析结果按文档持久化：重进/重启后结果与圆灯颜色不丢失
            store.saveAnalysis(res, source: analysisSource ?? "local", for: item.id)
            if cloudFailed {
                let brief = cloudError.count > 50 ? String(cloudError.prefix(50)) + "…" : cloudError
                showToast("云端解析失败（\(brief)），已使用本地解析结果")
            }
            showAnalysis = true
        }
    }
}

/// 正文段落行（拆出子视图，避免 SwiftUI 大表达式类型检查超时）。
private struct ParagraphRow: View {
    let text: String
    let isHighlighted: Bool
    let index: Int
    var textColor: Color = .primary
    var onPlayFromHere: (() -> Void)? = nil

    var body: some View {
        Text(text)
            .foregroundColor(textColor)
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
            // 背景整屏统一（在最外层 VStack 设置），这里只保留朗读高亮层
            .overlay(isHighlighted ? Color.yellow.opacity(0.30) : Color.clear)
            .cornerRadius(6)
            .textSelection(.enabled)
            .id(index)
            // 长按正文弹出「从此处开始播放」（系统菜单，不干扰文字选择）
            .contextMenu {
                if let onPlayFromHere {
                    Button {
                        onPlayFromHere()
                    } label: {
                        Label("从此处开始播放", systemImage: "play.circle")
                    }
                }
            }
    }
}

/// 顶部提示条：断点续读入口。
private struct BannerView: View {
    let text: String
    let onResume: () -> Void

    var body: some View {
        HStack {
            Image(systemName: "bookmark.fill")
                .foregroundColor(.orange)
            Text(text)
                .font(.subheadline)
            Spacer()
            Button("继续朗读", action: onResume)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        }
        .padding(.horizontal)
        .padding(.vertical, 6)
        .background(Color.orange.opacity(0.12))
    }
}
