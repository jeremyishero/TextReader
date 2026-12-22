import Foundation
import AVFoundation
import CoreLogic
import MediaPlayer
import UIKit

/// 声音预听器：独立于播放器的合成器实例，用于「选定前先试听这个声音」。
/// 全局共享单例，避免与朗读播放互相打断。
@MainActor
final class VoicePreviewer: ObservableObject {
    static let shared = VoicePreviewer()
    private let synth = AVSpeechSynthesizer()
    private var audioPlayer: AVAudioPlayer?

    /// 用指定声音说一句「你好，我是中国人」。voice 传 nil 时用简体中文默认声。
    func preview(_ voice: AVSpeechSynthesisVoice?, rate: Float = 1.0, pitch: Float = 1.0) {
        synth.stopSpeaking(at: .immediate)
        audioPlayer?.stop()
        let utterance = AVSpeechUtterance(string: "你好，我是中国人")
        if let voice {
            utterance.voice = voice
        } else if let fallback = TTSPlayer.keepTingting(AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "zh-CN" }).first {
            utterance.voice = fallback
        }
        utterance.rate = min(max(rate * TTSPlayer.rateScale, 0.0), 1.0)
        utterance.pitchMultiplier = min(max(pitch, 0.5), 2.0)
        utterance.volume = 1.0
        synth.speak(utterance)
    }

    /// 播放已合成的音频数据（离线语音包试听用）。
    func playAudio(_ data: Data) {
        synth.stopSpeaking(at: .immediate)
        audioPlayer = try? AVAudioPlayer(data: data)
        audioPlayer?.play()
    }

    func stop() {
        synth.stopSpeaking(at: .immediate)
        audioPlayer?.stop()
    }
}

/// 自定义朗读规则（每文档最多 20 条）：
/// - replace：朗读前把「匹配文本」替换为「替换文本」（例：「……」→「……无语」）；
/// - skip：把「匹配文本」整体忽略/跳过（不朗读），如特殊符号、乱码、广告水印等。
/// 例：匹配「……」替换为「……无语」→ 人物说话出现省略号时会多读一句「无语」。
struct CustomRule: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case replace, skip }
    var kind: Kind
    var find: String
    var replace: String
    var id: String { kind.rawValue + "|" + find }

    init(kind: Kind = .replace, find: String, replace: String) {
        self.kind = kind
        self.find = find
        self.replace = replace
    }

    // 旧配置（< 每文档 rules.json）没有 kind 字段 → 补默认 .replace，避免反序列化失败
    private enum CodingKeys: String, CodingKey { case kind, find, replace }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decodeIfPresent(Kind.self, forKey: .kind) ?? .replace
        find = try c.decode(String.self, forKey: .find)
        replace = try c.decode(String.self, forKey: .replace)
    }
}

/// 朗读控制器：封装 AVSpeechSynthesizer + 云端 TTS 备选通道。
/// - 支持「未解析」模式（直接按句朗读）与「角色分声」模式（按分析结果朗读）。
/// - 角色用各自声音；情绪通过 rate/pitchMultiplier/volume 表达；旁白用中性默认声。
/// - 支持从指定段索引续读（进度记忆）；onIndexChange 供 UI 持久化进度。
/// - 支持简繁/中英自动切声（按段文本判定语言，选用对应声音）。
/// - 云端 TTS：优先走用户配置的云端接口合成，失败自动回退本地合成。
@MainActor
final class TTSPlayer: NSObject, ObservableObject {
    @Published var isPlaying = false
    /// 记录中断发生前是否在朗读：只有中断前在朗读、且系统建议恢复时才续读，
    /// 避免「退后台停、重进 App 又莫名自动朗读」。
    private var wasPlayingBeforeInterrupt = false
    /// 语速（显示标度）：1.0 = 正常人语速，范围 0.5–3.0。
    /// 内部朗读时乘以 rateScale 换算为 AVSpeechUtterance 标度（其 0.5 = 正常语速）。
    @Published var rate: Float = 1.0
    /// 段落间停顿（秒）：段末带 TextChunker.paragraphBreakMarker 时使用；默认 0（不停顿）。
    /// 由 ReadingView 按设置页「段落间停顿」注入，改动后下次起播生效。
    var paragraphPause: TimeInterval = 0
    /// 章节间停顿（秒）：当前段以「第X章/回/卷」开头时，取 max(段落停顿, 章节停顿)；默认 0。
    var chapterPause: TimeInterval = 0
    @Published var currentSegmentIndex: Int = -1
    /// 当前正在朗读的文本（供阅读页同步高亮段落）
    @Published var nowSpeakingText: String?

    /// 显示语速 → AVSpeech 内部语速 的换算系数（AVSpeech 的 0.5 = 正常语速）
    static let rateScale: Float = 0.5

    /// 每读到一个新段/分块回调一次（供 ReadingView 保存进度）
    var onIndexChange: ((Int, Bool) -> Void)?   // (index, isAnalyzedMode)

    /// 云端合成失败回退本地时回调一次（供 UI 弹出轻提示，不再静默回退）
    var onCloudFallback: (() -> Void)?

    private let synth = AVSpeechSynthesizer()

    /// 后台看门狗：切后台后 AVSpeech 的 didFinish 回调可能不触发（iOS 已知问题），
    /// 导致读完一段后流水线停住、无音频输出→App 被系统杀。每 3 秒检查一次：
    /// 若逻辑上在播放但既无系统声、也无音频播放器在发声，连续 2 次判定卡住→主动推进下一段。
    private var watchdogTask: Task<Void, Never>?
    private var stalledCount = 0
    /// 当前正在朗读的 utterance（弱引用，仅用于 didCancel 清理，不作 didFinish 准入校验）。
    /// 注意：AVSpeechSynthesizer 可能替换传入的 utterance 实例，didFinish 用 === 身份校验
    /// 会误杀正常完成回调 → advance 不执行 → 切章后流水线卡死。故 didFinish 只依赖 isPlaying。
    private weak var currentUtterance: AVSpeechUtterance?
    /// 后台保活任务：audio 后台模式虽允许播放，但申请后台任务可降低被系统挂起/回收的概率。
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var segments: [SpeechSegment] = []
    private var plainChunks: [String] = []
    private var roleVoices: [String: AVSpeechSynthesisVoice] = [:]
    /// 每角色音高补偿（性别音高补偿/手动微调），默认 1.0
    private var rolePitches: [String: Float] = [:]
    /// 每角色性别（离线语音包按性别路由音色用）
    private var roleGenders: [String: Gender] = [:]
    private var defaultVoice: AVSpeechSynthesisVoice?
    private var languageVoices: [ScriptLanguage: AVSpeechSynthesisVoice] = [:]
    var autoVoiceSwitch = true
    private var currentIndex = 0
    private var mode: PlayMode = .plain

    // MARK: 预取流水线（消除「解析一段读一段」的卡顿）
    /// 已就绪的待播单元：离线/云端 TTS 为合成好的音频 Data；系统 AVSpeech 为预构建的 AVSpeechUtterance。
    /// 播放到第 k 段时，其后的段已在后台并行合成/构建好，从而朗读连续、不再逐段卡顿。
    private enum PreparedUnit {
        case audio(Data, fallback: String, notice: String?)
        case utterance(AVSpeechUtterance)
    }
    /// 已准备好的单元（索引 → 单元）。轮到该段时直接消费，无需现场等待合成。
    private var prepared: [Int: PreparedUnit] = [:]
    /// 进行中的预取任务（索引 → Task）。
    private var prepTasks: [Int: Task<PreparedUnit?, Never>] = [:]
    /// 预取窗口：当前段播放时预合成其后多少段。
    /// 引擎串行、单段可达 10-45 秒（真机日志实测）。窗口越大，切后台瞬间排队未完成的
    /// 合成越多——这些残留任务曾导致后台持续烧 CPU 被强杀。取 3：兼顾前台音色命中
    /// 与「切后台时最多 2-3 个残留」，配合 OfflineTTSManager 的合成代次跳过机制。
    private let prefetchDepth = 3

    /// 前台/后台标志：进后台后禁止启动新的离线/云端合成。
    /// 真机日志证实：后台合成被 iOS CPU 节流拖到 20 秒/段，持续占用导致 App 被强杀；
    /// 而合成结果因段早已读完而 100% 作废。进后台只播放已备好的音频 + 系统声。
    private var isSceneActive = true

    /// 合成优先级：离线语音包 → 云端 TTS → 本地 AVSpeech。
    /// offlineProvider/cloudProvider 由 ReadingView 按当前文档/设置注入，未启用时返回 nil 自动降级。
    var offlineProvider: ((String, Gender, String) async -> Data?)?
    var cloudProvider: ((String) async -> Data?)?

    /// 角色面板手工指定的离线包：characterId → (packId, sid)。命中时绕过性别池自动分配。
    var manualOfflinePacks: [String: (packId: String, sid: Int32)] = [:]
    /// 主角/配角声音槽（characterId → 指定声音），由 ReadingView 按全局设置+角色重要度构建。
    /// 优先级低于手工指定(manualOfflinePacks)、高于性别池自动分配。
    var roleSlotVoices: [String: (packId: String, sid: Int32)] = [:]
    /// 角色面板手工指定了「系统声」的角色：跳过离线/云端合成，强制走 AVSpeech 的 roleVoices，
    /// 否则离线（优先级更高）会无声覆盖用户的选择。
    var manualSystemVoiceIds: Set<String> = []
    /// 手工离线包的合成通道。刻意做成「只收值类型参数」的非隔离闭包：
    /// 闭包体不得捕获 player/settings 等 @MainActor 对象，否则会从播放热路径跨 actor 同步读取，
    /// 导致预取任务挂起、整段朗读无声。由 ReadingView 在 configurePlayer 里注入。
    var manualOfflineSynth: ((String, String, Int32, Float) async -> Data?)?
    private var audioPlayer: AVAudioPlayer?
    /// 当前段原始文本（未经规则替换），供异步合成完成后的归属校验
    private var speakingRawText: String?

    /// 自定义朗读规则（由 ReadingView 按文档注入；本地/云端朗读前统一应用）
    var customRules: [CustomRule] = []

    /// 依次应用自定义规则：替换类按「匹配 → 替换」，跳过类把匹配内容整体移除。
    private func applyCustomRules(_ text: String) -> String {
        guard !customRules.isEmpty else { return text }
        var out = text
        for rule in customRules where !rule.find.isEmpty {
            switch rule.kind {
            case .replace:
                out = out.replacingOccurrences(of: rule.find, with: rule.replace)
            case .skip:
                out = out.replacingOccurrences(of: rule.find, with: "")
            }
        }
        return out
    }

    // 全局播放条共享状态（App 各界面共用同一个 player 实例）
    /// 角色分声开关（阅读页与全局播放条共享）。初值取用户上次手动选择的偏好（UserDefaults），
    /// 使新进入 APP 时沿用上次选择；运行时的按进度还原/缓存降级只改此值，不写回偏好。
    @Published var useAnalyzedPlayback: Bool = UserDefaults.standard.bool(forKey: "useAnalyzedPlayback")
    /// 播放会话结束计数：stop()/自然播完时 +1，供倒计时管理器区分「暂停」与「结束」。
    @Published var sessionEnded: Int = 0
    @Published var activeTitle: String? = nil           // 当前正在朗读的文档标题（播放条显示）
    /// 当前正在朗读的章节（播放条显示，如"第3章 369 洞府"）；nil 表示未知/无章节。
    @Published var activeChapter: String? = nil
    /// 当前已装载/正在朗读的文档 id（UUID 字符串）；nil 表示没有任何书装载。
    /// 用于判断「正在播放的是不是当前这本书」，从而决定阅读页底部控制条只显示「播放本书」还是完整控制。
    @Published var currentDocumentId: String? = nil
    /// 当前正在显示的阅读页所属文档 id（由 ReadingView 在 onAppear/onDisappear 维护）；
    /// nil 表示当前不在任何阅读页（如主界面/文档列表）。
    @Published var readingViewBookId: String? = nil
    /// 阅读页 10 秒无触摸后隐藏工具栏时，跨层通知根视图的底部播放条同步隐藏。
    @Published var barsHidden: Bool = false

    /// 静音保活：让系统显示锁屏/控制中心播放卡片（AVSpeechSynthesizer 自身不会触发）
    private let silentKeeper = SilentAudioKeeper()
    /// 由 ReadingView 注入：从指定段索引开始朗读（nil = 从头）；全局播放条在尚无内容时调用它
    var startPlaybackHandler: ((Int?) -> Void)?
    /// 由 ReadingView 注入：打开章节目录
    var openTOCHandler: (() -> Void)?

    /// 是否已装载可播放内容（全局播放条据此显示 播放 / 继续 / 无内容）
    var isLoaded: Bool { !segments.isEmpty || !plainChunks.isEmpty }

    /// 全局播放条 / 锁屏控件请求开始朗读
    func requestStartPlayback(from index: Int? = nil) {
        startPlaybackHandler?(index)
    }

    /// 主界面（无阅读页）点播放：自动续播最近一次有进度的书。
    /// 返回是否成功启动。注意主界面没有 ReadingView 注入的 startPlaybackHandler，
    /// 因此这里自行装载文档、还原声音配置并从保存的段索引起播。
    @discardableResult
    func resumeLastBook(store: DocumentStore, settings: AppSettings) -> Bool {
        // 找最近有朗读进度的文档
        guard let item = store.documents.filter({ $0.progress != nil })
                .max(by: { ($0.progress?.updatedAt ?? .distantPast) < ($1.progress?.updatedAt ?? .distantPast) }),
              let progress = item.progress,
              let text = store.text(for: item), !text.isEmpty else {
            AppLogger.log("resumeLastBook: 无可用进度记录")
            return false
        }

        rate = settings.defaultRate
        autoVoiceSwitch = settings.autoVoiceSwitch
        // 声音配置：用默认声 + 用户指定的各语种声；主界面无手选音色上下文，清空手工映射走自动分配
        let fallbackVoice = TTSPlayer.pickVoice(preferGender: .neutral)
        let defaultVoice = settings.defaultVoiceIdentifier
            .flatMap({ AVSpeechSynthesisVoice(identifier: $0) })
            .flatMap({ TTSPlayer.isAllowedSystemVoice($0) ? $0 : nil }) ?? fallbackVoice
        setDefaultVoice(defaultVoice)
        var langMap: [ScriptLanguage: AVSpeechSynthesisVoice] = [:]
        if let v = settings.voiceZhHans.flatMap({ AVSpeechSynthesisVoice(identifier: $0) })
                .flatMap({ TTSPlayer.isAllowedSystemVoice($0) ? $0 : nil }) ?? defaultVoice {
            langMap[.zhHans] = v
        }
        if let v = settings.voiceZhHant.flatMap({ AVSpeechSynthesisVoice(identifier: $0) })
                .flatMap({ TTSPlayer.isAllowedSystemVoice($0) ? $0 : nil }) ?? TTSPlayer.pickVoice(language: "zh-TW") {
            langMap[.zhHant] = v
        }
        if let v = settings.voiceEn.flatMap({ AVSpeechSynthesisVoice(identifier: $0) })
                .flatMap({ TTSPlayer.isAllowedSystemVoice($0) ? $0 : nil }) ?? TTSPlayer.pickVoice(language: "en-US") {
            langMap[.english] = v
        }
        setLanguageVoices(langMap)
        manualOfflinePacks = [:]
        manualSystemVoiceIds = []

        let cloud = settings.cloudTTSEnabled && !settings.cloudTTSApiKey.isEmpty
        let wantAnalyzed = progress.analyzed
        let cached = store.loadAnalysis(for: item.id)
        let canAnalyze = wantAnalyzed && cached != nil && !(cached!.result.segments.isEmpty)

        var start = progress.segmentIndex
        // 保存的分声模式与当前可用缓存不一致：用阅读段落重新映射，避免索引串位
        if wantAnalyzed != canAnalyze, let para = progress.paragraphIndex {
            let texts = canAnalyze ? cached!.result.segments.map { $0.text } : TextChunker().chunk(text)
            let paras = ChapterLocator.paragraphs(of: text)
            var found = 0
            for (i, segText) in texts.enumerated() {
                guard let p = ChapterLocator.paragraphIndex(forSegmentText: segText, paragraphs: paras) else { continue }
                if p >= para { found = i; break }
                found = i
            }
            start = found
        }

        activeTitle = item.name
        currentDocumentId = item.id.uuidString
        useAnalyzedPlayback = canAnalyze

        if canAnalyze, let a = cached?.result {
            let safeStart = max(0, min(start, a.segments.count - 1))
            activeChapter = ChapterLocator.describe(segmentText: a.segments[safeStart].text, fullText: text)
            // 分声角色声音分配（无手选覆盖，走自动）
            if !a.roles.isEmpty {
                let assign = TTSPlayer.assignVoicesAndPitches(roles: a.roles)
                var roleVoices: [String: AVSpeechSynthesisVoice] = [:]
                var pitches: [String: Float] = [:]
                var genders: [String: Gender] = [:]
                for role in a.roles {
                    roleVoices[role.id] = assign.voices[role.id]
                    pitches[role.id] = assign.pitches[role.id] ?? 1.0
                    genders[role.id] = role.gender
                }
                setRoleGenders(genders)
                setRoleVoices(roleVoices)
                setRolePitches(pitches)
            }
            playSegments(a.segments, startIndex: safeStart, cloud: cloud)
        } else {
            let chunks = TextChunker().chunk(text)
            guard !chunks.isEmpty else { return false }
            let safeStart = max(0, min(start, chunks.count - 1))
            activeChapter = ChapterLocator.describe(segmentText: chunks[safeStart], fullText: text)
            playPlain(chunks, startIndex: safeStart, cloud: cloud)
        }
        AppLogger.log("resumeLastBook: \(item.name) start=\(start) analyzed=\(canAnalyze)")
        return true
    }

    private enum PlayMode { case plain, segments }

    override init() {
        super.init()
        synth.delegate = self
        setupRemoteCommands()
        // 音频会话被打断（来电/其他 App 抢音频/锁屏）后恢复朗读：
        // 之前没有任何 interruption 监听，中断结束后会话停在非激活态，朗读再也不出声，
        // 表现为「读一会儿自动停/看着像 App 退出了」。
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] note in
            guard let self else { return }
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            Task { @MainActor in
                switch type {
                case .began:
                    AppLogger.log("audio interruption BEGAN isPlaying=\(self.isPlaying)")
                    self.wasPlayingBeforeInterrupt = self.isPlaying
                    // 中断期间暂停发声但不改 isPlaying（保持“逻辑上在播放”的状态，锁屏控件仍显示播放）
                    self.synth.pauseSpeaking(at: .word)
                    self.audioPlayer?.pause()
                case .ended:
                    AppLogger.log("audio interruption ENDED wasPlaying=\(self.wasPlayingBeforeInterrupt)")
                    let optRaw = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                    let opts = AVAudioSession.InterruptionOptions(rawValue: optRaw)
                    try? AVAudioSession.sharedInstance().setActive(true, options: .notifyOthersOnDeactivation)
                    // 只有「中断前确实在朗读」才恢复：避免进后台被系统暂停后、重进 App 又自动读起来
                    if self.wasPlayingBeforeInterrupt && opts.contains(.shouldResume) {
                        self.audioPlayer?.play()
                        self.synth.continueSpeaking()
                    } else if self.wasPlayingBeforeInterrupt {
                        // 系统未建议恢复：用 resume() 走完整恢复路径（含预取重启）
                        self.resume()
                    }
                    self.wasPlayingBeforeInterrupt = false
                @unknown default: break
                }
            }
        }
        startWatchdog()
    }

    /// 看门狗：持续检查「逻辑在播放但无实际发声」的卡住状态（后台 AVSpeech didFinish 失效）。
    /// 连续 2 次（6 秒）判定无声就主动重新朗读当前段，保证后台音频不断、App 不被系统回收。
    private func startWatchdog() {
        watchdogTask = Task { @MainActor [weak self] in
            while true {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self, !Task.isCancelled else { return }
                // 前台/后台都需要看门狗：实测 stop 后重新起播时 didFinish 偶发不触发，
                // 前台此前完全不检测 → 表现为「卡住像死了」且无自愈。
                guard self.isPlaying else { self.stalledCount = 0; continue }
                // 有任意一种发声在进行就视为正常
                if self.synth.isSpeaking || (self.audioPlayer?.isPlaying ?? false) {
                    self.stalledCount = 0
                    continue
                }
                // 逻辑在播却无声：前台连续 3 次（9 秒）、后台连续 4 次（12 秒）判定卡住，
                // 阈值大于任何段落/章节停顿，避免误判正常间隙。
                let limit = self.isSceneActive ? 3 : 4
                self.stalledCount += 1
                if self.stalledCount >= limit {
                    self.stalledCount = 0
                    AppLogger.log("看门狗：无声卡住(scene=\(self.isSceneActive)) idx=\(self.currentIndex) → 重新朗读本段")
                    if let raw = self.currentText() {
                        self.synth.stopSpeaking(at: .immediate)
                        self.forceSpeakSystem(raw: raw, idx: self.currentIndex)
                    }
                }
            }
        }
    }

    // MARK: 声音配置

    /// 简体中文（zh-CN）系统声白名单：只放行 Tingting。
    /// 其余 zh-CN 系统声念中文口音生硬（用户明确要求全部去掉）；其它语言不受限。
    static func isAllowedSystemVoice(_ v: AVSpeechSynthesisVoice) -> Bool {
        if v.language.hasPrefix("zh-CN") { return v.name.lowercased().contains("tingting") }
        return true
    }

    /// 从列表中只保留 Tingting；若设备上没有 Tingting 则原样返回（防呆：不致无中文声可选）。
    /// 对非 zh-CN 列表（繁体/英文）无影响，原样通过。
    static func keepTingting(_ voices: [AVSpeechSynthesisVoice]) -> [AVSpeechSynthesisVoice] {
        let tt = voices.filter { isAllowedSystemVoice($0) }
        return tt.isEmpty ? voices : tt
    }

    /// 按语言与性别挑选离线语音（AVSpeechSynthesisVoice 不直接暴露性别，用名称关键词兜底）。
    static func pickVoice(language: String = "zh-CN", preferGender: Gender? = nil) -> AVSpeechSynthesisVoice? {
        let voices = keepTingting(AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix(language) })
        if let g = preferGender, g != .neutral {
            let keyword = g == .male ? "Male" : "Female"
            if let v = voices.first(where: { $0.name.contains(keyword) }) { return v }
        }
        return voices.first ?? AVSpeechSynthesisVoice(language: language)
    }

    func setRoleVoices(_ map: [String: AVSpeechSynthesisVoice]) { roleVoices = map }
    func setRolePitches(_ map: [String: Float]) { rolePitches = map }
    func setRoleGenders(_ map: [String: Gender]) { roleGenders = map }
    func setDefaultVoice(_ v: AVSpeechSynthesisVoice?) { defaultVoice = v }
    func setLanguageVoices(_ map: [ScriptLanguage: AVSpeechSynthesisVoice]) { languageVoices = map }

    /// 按性别池 + 轮转为各角色分配声音与音高：
    /// - 声音池优先简体中文普通话（zh-CN），其次 zh-Hans，再退到 zh 系列，避免选到粤/台口音读出「洋腔洋调」；
    /// - 男角色从「男声池」取、女角色从「女声池」取、中性/未知从「中性池」取；
    /// - 同一性别的不同角色依次轮转池内不同声音（男 A / 男 B 声音不同）；
    /// - 按 role.id 分配一次，同一角色（含所有别名）全程固定同一声音；
    /// - **性别音高补偿**：若设备没有性别命名的声音素材（男声池/女声池为空），男角色音高 ×0.85、
    ///   女角色 ×1.12，保证男女听感有区分；池存在时音高 1.0 不干预。
    /// 声音性别依据系统声音名称中的 Male/Female/男/女 关键词（注意先判 Female 再判 Male）。
    static func assignVoicesAndPitches(roles: [CharacterRole]) -> (voices: [String: AVSpeechSynthesisVoice], pitches: [String: Float]) {
        let all = AVSpeechSynthesisVoice.speechVoices()
        // 白名单：zh-CN 只保留 Tingting，其余念中文别扭的系统声不进分配池；
        // 池内只剩 Tingting 时按既有设计走「性别音高补偿」（男 0.80 / 女 1.18）区分角色。
        var poolBase = keepTingting(all.filter { $0.language == "zh-CN" })
        if poolBase.isEmpty { poolBase = all.filter { $0.language.hasPrefix("zh-Hans") } }
        if poolBase.isEmpty { poolBase = all.filter { $0.language.hasPrefix("zh") } }
        if poolBase.isEmpty { poolBase = all }

        var malePool: [AVSpeechSynthesisVoice] = []
        var femalePool: [AVSpeechSynthesisVoice] = []
        var neutralPool: [AVSpeechSynthesisVoice] = []
        for v in poolBase {
            let n = v.name
            if n.contains("Female") || n.contains("female") || n.contains("女") {
                femalePool.append(v)
            } else if n.contains("Male") || n.contains("male") || n.contains("男") {
                malePool.append(v)
            } else {
                neutralPool.append(v)
            }
        }
        let hadMalePool = !malePool.isEmpty
        let hadFemalePool = !femalePool.isEmpty
        if malePool.isEmpty { malePool = Array((neutralPool + femalePool).prefix(2)) }
        if femalePool.isEmpty { femalePool = Array((neutralPool + malePool).prefix(2)) }
        if neutralPool.isEmpty { neutralPool = poolBase }

        var voices: [String: AVSpeechSynthesisVoice] = [:]
        var pitches: [String: Float] = [:]
        // 不重复分配：按角色顺序依次占用池内不同音色；池用尽后回退该性别默认声，
        // 并用递增音高偏移区分，避免大量角色听起来完全一样。
        func assignPool(_ pool: [AVSpeechSynthesisVoice], genderPitch: Float,
                        roles: [CharacterRole], used: inout Set<String>) {
            var cursor = 0
            for role in roles {
                if cursor < pool.count {
                    let v = pool[cursor]; cursor += 1
                    voices[role.id] = v; pitches[role.id] = genderPitch
                    used.insert(v.identifier)
                } else {
                    // 声音资源用完 → 系统默认声 + 音高递增区分（0.86 ~ 1.22）
                    let fallback = pool.first ?? poolBase.first
                    voices[role.id] = fallback
                    let steps = cursor - pool.count
                    pitches[role.id] = genderPitch * (0.86 + Float(steps % 5) * 0.09)
                    cursor += 1
                }
            }
        }
        var used = Set<String>()
        assignPool(malePool,   genderPitch: hadMalePool ? 1.0 : 0.80,
                   roles: roles.filter { $0.gender == .male || $0.gender == .eunuch }, used: &used)
        assignPool(femalePool, genderPitch: hadFemalePool ? 1.0 : 1.18,
                   roles: roles.filter { $0.gender == .female }, used: &used)
        assignPool(neutralPool, genderPitch: 1.0,
                   roles: roles.filter { $0.gender == .neutral }, used: &used)
        // 补漏（极端：完全没有池）
        for role in roles where voices[role.id] == nil {
            if let any = poolBase.first { voices[role.id] = any; pitches[role.id] = 1.0 }
        }
        return (voices, pitches)
    }

    /// 按文本语言选声（自动切声开启时生效）。
    private func voiceForText(_ text: String) -> AVSpeechSynthesisVoice? {
        guard autoVoiceSwitch, !languageVoices.isEmpty else { return nil }
        let lang = LanguageRouter().detect(text)
        return languageVoices[lang]
    }

    // MARK: 前后台切换

    /// 由 ReadingView 的 scenePhase 调用。进后台停合成（已在途的无法中断，但不再新增），
    /// 回前台恢复预取。避免后台合成被 CPU 节流拖垮 App。
    func setSceneActive(_ active: Bool) {
        isSceneActive = active
        if active {
            AppLogger.log("回到前台：恢复预取 isPlaying=\(isPlaying) idx=\(currentIndex)")
            endBackgroundTask()
            if isPlaying { prefetch(from: currentIndex + 1) }
        } else {
            AppLogger.log("进入后台：暂停新合成 isPlaying=\(isPlaying) idx=\(currentIndex)")
            beginBackgroundTask()
        }
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "TextReader 后台朗读") { [weak self] in
            // 系统即将回收：结束旧任务并重新申请，争取更多时间（朗读是合法 audio 后台用途）
            guard let self else { return }
            AppLogger.log("后台任务即将到期，续期")
            self.endBackgroundTask()
            self.beginBackgroundTask()
        }
        AppLogger.log("后台保活任务已申请")
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: 播放控制

    func playSegments(_ segments: [SpeechSegment], startIndex: Int = 0, cloud: Bool = false) {
        AppLogger.log("playSegments count=\(segments.count) start=\(startIndex) cloud=\(cloud)")
        // 切章/重新起播：必须先掐断上一次的朗读，否则旧 synth utterance / 离线 audioPlayer
        // 会继续读出声，和新内容重叠——用户所见「旧音继续读半天才切/读完才停」。
        // 先把 isPlaying 置 false，避免 stopSpeaking 触发的 didFinish→advance 误推进。
        isPlaying = false
        audioPlayer?.stop()
        audioPlayer = nil
        synth.stopSpeaking(at: .immediate)
        resetPipeline()
        self.segments = segments
        self.mode = .segments
        currentIndex = max(0, min(startIndex, segments.count - 1))
        isPlaying = true
        silentKeeper.start()      // 静音保活 → 锁屏/控制中心显示播放卡片
        updateNowPlaying()
        speakCurrent()
    }

    func playPlain(_ chunks: [String], startIndex: Int = 0, cloud: Bool = false) {
        AppLogger.log("playPlain count=\(chunks.count) start=\(startIndex) cloud=\(cloud)")
        // 同 playSegments：先掐断旧朗读，防止串音/旧音继续。
        isPlaying = false
        audioPlayer?.stop()
        audioPlayer = nil
        synth.stopSpeaking(at: .immediate)
        resetPipeline()
        // 普通朗读（分声关闭）不做角色分读：清空角色声音分配字典，释放常驻内存，
        // 并确保 buildUtterance 的 .plain 分支不会误用残留角色音色。
        roleVoices.removeAll()
        rolePitches.removeAll()
        roleGenders.removeAll()
        manualOfflinePacks.removeAll()
        manualSystemVoiceIds.removeAll()
        self.plainChunks = chunks
        self.mode = .plain
        currentIndex = max(0, min(startIndex, chunks.count - 1))
        isPlaying = true
        silentKeeper.start()      // 静音保活 → 锁屏/控制中心显示播放卡片
        updateNowPlaying()
        speakCurrent()
    }

    func pause() {
        AppLogger.log("pause called")
        audioPlayer?.pause()
        silentKeeper.pause()      // 暂停静音但保留播放器 → 锁屏卡片保留，可点继续
        synth.pauseSpeaking(at: .word)
        isPlaying = false
        updateNowPlaying()
    }

    func resume() {
        AppLogger.log("resume called")
        audioPlayer?.play()
        silentKeeper.resume()     // 恢复静音保活
        synth.continueSpeaking()
        isPlaying = true
        updateNowPlaying()
        prefetch(from: currentIndex + 1)
    }

    /// 快退/快进（秒）。离线/云端音频路径精确按时间跳转；系统 TTS 没有时间轴，按「段」近似。
    /// - 离线/云端：AVAudioPlayer 直接改 currentTime（±seconds，并限制在 0~duration）。
    /// - 系统 AVSpeechSynthesizer：后退=从当前段开头重读（≈回到上一句），前进=跳到下一段。
    func seek(by seconds: TimeInterval) {
        if let ap = audioPlayer, ap.duration > 0 {
            ap.currentTime = min(max(ap.currentTime + seconds, 0), ap.duration)
            updateNowPlaying()
            return
        }
        guard isPlaying else { return }
        // 系统 TTS 无时间轴：先停掉当前朗读（isPlaying 置 false，确保 stopSpeaking 即便触发
        // didFinish→advance 也不会重复推进），再从目标段重新开始，避免旧朗读排队/跳两段。
        isPlaying = false
        audioPlayer?.stop()
        synth.stopSpeaking(at: .immediate)
        resetPipeline()
        let total = (mode == .segments ? segments.count : plainChunks.count)
        let target = seconds < 0 ? currentIndex : currentIndex + 1
        guard target < total else { stop(); return }
        currentIndex = target
        isPlaying = true
        speakCurrent()
        updateNowPlaying()
    }

    func stop() {
        AppLogger.log("stop called (isPlaying=\(isPlaying) idx=\(currentIndex))")
        resetPipeline()
        // 停止离线/云端合成流水线：engineQueue 里排队或正在跑的合成无法被中断（C 层无中断 API），
        // 但递增代次后它们完成时会被丢弃，不再写缓存/不发声——避免「停止后好像还在解析加载」。
        OfflineTTSManager.shared.pauseSynthesis()
        audioPlayer?.stop()
        audioPlayer?.delegate = nil
        silentKeeper.stop()       // 停止静音保活 → 锁屏卡片消失
        synth.stopSpeaking(at: .immediate)
        currentUtterance = nil    // 断开旧 utterance 引用，避免其延迟 didFinish 影响下次起播
        audioPlayer = nil
        currentDocumentId = nil   // 停止即结束本次播放会话，当前书标记清空
        sessionEnded += 1
        isPlaying = false
        // 清空已装载内容：停止即结束本次播放会话，让 isLoaded 归 false。
        // 否则播放条会显示「继续」并走 resume()，而此时已无内容可续（既不会重播、也跳不到断点）。
        // 清空后按钮变「播放」，经 requestStartPlayback(from:nil) 由 ReadingView 按保存进度重新起播。
        segments = []
        plainChunks = []
        currentIndex = 0
        currentSegmentIndex = -1
        nowSpeakingText = nil
        speakingRawText = nil
        updateNowPlaying()
    }

    private func finish() {
        sessionEnded += 1
        isPlaying = false
        silentKeeper.stop()       // 自然读完：停止保活，锁屏卡片消失
        currentSegmentIndex = -1
        nowSpeakingText = nil
        updateNowPlaying()
    }

    // MARK: 锁屏 / 后台（最小化）媒体控制

    /// 注册锁屏 / 控制中心 / 灵动岛的媒体控制：最小化 App 后仍显示「正在播放」小窗并可控制。
    private func setupRemoteCommands() {
        let rc = MPRemoteCommandCenter.shared()
        rc.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.remoteResume() }
            return .success
        }
        rc.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        // 锁屏/控制中心的「停止」按钮：此前未注册，按了没反应。
        rc.stopCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }   // 语义=停止发声；保留会话便于「继续」
            return .success
        }
        rc.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.remoteToggle() }
            return .success
        }
        rc.skipBackwardCommand.preferredIntervals = [5.0]
        rc.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.seek(by: -5) }
            return .success
        }
        rc.skipForwardCommand.preferredIntervals = [5.0]
        rc.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.seek(by: 5) }
            return .success
        }
        rc.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.seek(by: -5) }
            return .success
        }
        rc.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.seek(by: 5) }
            return .success
        }
    }

    private func remoteResume() {
        if isLoaded { resume() } else { requestStartPlayback() }
    }
    private func remoteToggle() {
        if isPlaying { pause() }
        else if isLoaded { resume() }
        else { requestStartPlayback() }
    }

    /// 刷新锁屏「正在播放」信息（标题 + 进度 + 速率）。
    private func updateNowPlaying() {
        var info: [String: Any] = [:]
        info[MPMediaItemPropertyTitle] = activeTitle ?? "朗读"
        info[MPMediaItemPropertyArtist] = "TextReader"
        if let chapter = activeChapter {
            info[MPMediaItemPropertyAlbumTitle] = chapter
        }
        if let ap = audioPlayer, ap.duration > 0 {
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = ap.currentTime
            info[MPMediaItemPropertyPlaybackDuration] = ap.duration
        } else {
            // 系统 TTS 路径无时间轴：给一个占位时长，确保锁屏卡片正常渲染（含进度条）
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = 0
            info[MPMediaItemPropertyPlaybackDuration] = 3600
        }
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? 1.0 : 0.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func currentText() -> String? {
        switch mode {
        case .segments: return currentIndex < segments.count ? segments[currentIndex].text : nil
        case .plain: return currentIndex < plainChunks.count ? plainChunks[currentIndex] : nil
        }
    }

    private func speakCurrent() {
        let idx = currentIndex
        guard let raw = currentText() else { finish(); return }
        // 已预取好：直接消费，零等待；否则按需准备（后台合成/构建），准备完再播。
        if let p = prepared.removeValue(forKey: idx) {
            consumePrepared(p, raw: raw, idx: idx)
            prefetch(from: idx + 1)
            return
        }
        // 预取未就绪：立即用系统声朗读，零等待。
        // 真机日志实测：离线合成 10-20 秒/段，而朗读 5-7 秒/段——任何"等待"都等不到，
        // 只会制造停顿。离线音色完全依赖前置预取命中（窗口 8 提前备货），不在当前段等待。
        AppLogger.log("speakCurrent idx=\(idx) 预取未命中 → 系统声（零等待）")
        forceSpeakSystem(raw: raw, idx: idx)
        // 当前段已开播：后台/前台都继续维护预取窗口（后台 buildPrepared 会自动跳过合成）
        prefetch(from: idx + 1)
    }

    /// 统一 speak 入口：记录当前 utterance，供 didFinish 校验身份，避免旧回调误推进。
    /// 单通道互斥：启动系统声前必须先停掉离线/云端 WAV 播放器，否则会出现
    /// 「AVAudioPlayer 播离线音 + AVSpeechSynthesizer 播系统声」两个声音叠加。
    private func speakUtterance(_ u: AVSpeechUtterance) {
        // 停掉音色试听残留：试听器是独立 synth/audioPlayer 单例，若之前在设置/解析页试听过，
        // 其声音可能与主朗读叠加。主朗读一旦起播，试听必须让位。
        VoicePreviewer.shared.stop()
        audioPlayer?.stop()
        audioPlayer?.delegate = nil
        audioPlayer = nil
        currentUtterance = u
        synth.speak(u)
    }

    /// 强制用系统声朗读本段，确保一定有 speak 推进流水线（避免卡死）。
    private func forceSpeakSystem(raw: String, idx: Int) {
        currentSegmentIndex = idx
        speakingRawText = raw
        nowSpeakingText = raw
        onIndexChange?(idx, mode == .segments)
        updateNowPlaying()
        speakUtterance(buildUtterance(for: idx, text: raw))
    }

    /// 给异步任务加超时：超时立即返回 nil，不等待原任务（原任务后台继续但不阻塞朗读）。
    /// 注意：不能用 withTaskGroup——它的 body 结束时会等待所有子任务，超时里 cancelAll 对
    /// 不响应取消的 engineQueue 合成无效，导致「8秒超时」形同虚设、引擎卡住仍永久无声。
    private static func withTimeout<T>(seconds: Double,
                                       operation: @escaping () async -> T?) async -> T? {
        await withCheckedContinuation { (cont: CheckedContinuation<T?, Never>) in
            let lock = NSLock()
            var finished = false
            func deliver(_ value: T?) {
                lock.lock()
                if finished { lock.unlock(); return }
                finished = true
                lock.unlock()
                cont.resume(returning: value)
            }
            // 真正的合成任务
            Task {
                let v = await operation()
                deliver(v)
            }
            // 超时竞速：先到者胜
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                deliver(nil)
            }
        }
    }

    // MARK: 预取流水线实现

    /// 当前总段数（取决于模式）。
    private func totalCount() -> Int {
        mode == .segments ? segments.count : plainChunks.count
    }

    /// 流水线代次：每次 stop / 切章 / 重新起播 +1。
    /// 旧的预取 Task 无法被真正取消（串行 engineQueue 里的 C 层合成为响应 cancel），
    /// 用 generation 让它们完成时识别「我已过期」，不写回 prepared、不误删新章节的任务——
    /// 否则切章后旧音频会污染新章节，或旧 Task 的 defer 把新 Task 从 prepTasks 里删掉，
    /// 导致新章节等待一个已取消的 Task、永久无声。
    private var pipelineGeneration: Int = 0

    /// 取消所有预取任务并清空缓冲（停止 / 跳转 / 重新开始时调用）。
    private func resetPipeline() {
        pipelineGeneration += 1
        for (_, t) in prepTasks { t.cancel() }
        prepTasks.removeAll()
        prepared.removeAll()
    }

    /// 用户关闭分声时调用：清空全部角色分读状态（声音分配 / 性别 / 手工映射），
    /// 释放内存并让后续朗读走纯旁白，不再做任何角色分读计算。
    /// 注意：只清状态 + 取消旧预取，不主动启动新合成（prefetch）——
    /// 这些字典操作是 O(角色数)，微秒级、全在主线程同步完成，不阻塞朗读；
    /// 新预取由「当前段读完 → advance → speakCurrent」的自然流程重建，避免此处集中触发
    /// 多路 VITS 合成造成瞬间 CPU 峰值。当前正在朗读的段完全不受影响。
    func clearRolePlaybackState() {
        roleVoices.removeAll()
        rolePitches.removeAll()
        roleGenders.removeAll()
        roleSlotVoices.removeAll()
        manualOfflinePacks.removeAll()
        manualSystemVoiceIds.removeAll()
        discardUpcomingPreparations()
    }

    /// 仅丢弃「当前段之后」的预取音频/任务，不启动新预取。
    private func discardUpcomingPreparations() {
        let keep = currentIndex
        for (idx, t) in prepTasks where idx > keep { t.cancel() }
        prepTasks = prepTasks.filter { $0.key <= keep }
        prepared = prepared.filter { $0.key <= keep }
    }

    /// 声音配置变更后调用：丢掉「当前段之后」已缓存的预取音频，让后续段用新声音重建。
    /// 当前正在朗读的段不受影响（读完当前段后切换，符合用户预期）。
    func refreshVoiceForUpcoming() {
        discardUpcomingPreparations()
        if isPlaying { prefetch(from: currentIndex + 1) }
    }

    /// 取（或创建）某个索引的预取任务；任务完成会把单元写入 prepared 缓存。
    private func prepTask(for idx: Int) -> Task<PreparedUnit?, Never> {
        if let t = prepTasks[idx] { return t }
        let gen = pipelineGeneration
        let t = Task { @MainActor () async -> PreparedUnit? in
            guard idx >= 0 else { return nil }
            let unit = await self.buildPrepared(idx)
            // 代次变了（stop/切章）：旧结果作废，不写回、不动当前 prepTasks
            guard self.pipelineGeneration == gen else { return nil }
            self.prepTasks.removeValue(forKey: idx)
            if let u = unit { self.prepared[idx] = u }
            return unit
        }
        prepTasks[idx] = t
        return t
    }

    /// 预合成/预构建 [from, from+prefetchDepth) 的后续段（并发）。已就绪或在途的跳过。
    /// 同时释放窗口之前的已播放缓冲，避免内存无限增长。
    private func prefetch(from start: Int) {
        let total = totalCount()
        guard isPlaying, start < total else { return }
        // 后台仍创建预取任务：buildPrepared 在后台会先查磁盘缓存（命中即离线音色），
        // 未命中才走系统声、绝不启动新合成。后台窗口缩小到 2，减少磁盘 IO 与内存占用。
        let depth = isSceneActive ? prefetchDepth : 2
        let end = min(start + depth, total)
        for i in start..<end {
            if prepared[i] == nil && prepTasks[i] == nil {
                prepTasks[i] = prepTask(for: i)
            }
        }
        let keepFrom = max(0, start - 1)
        let toRemove = prepared.keys.filter { $0 < keepFrom }
        for k in toRemove { prepared.removeValue(forKey: k) }
    }

    /// 当前音色签名（在主线程读取所有音色状态，生成缓存 key 的一部分）。
    /// 音色设置一变，签名变 → 旧缓存自动失效，不会用到旧声音。
    private var voiceSignature: String {
        AudioCache.voiceSignature(
            documentId: currentDocumentId,
            mode: mode == .segments ? "seg" : "plain",
            manualPacks: manualOfflinePacks,
            manualSystemIds: manualSystemVoiceIds,
            // 普通朗读（分声关闭）不按角色分读：不把角色槽拼进缓存键，
            // 避免逐段遍历角色槽（长文本每段的 CPU 开销）。
            roleSlots: mode == .segments ? roleSlotVoices : [:],
            defaultVoice: defaultVoice?.identifier,
            rate: rate
        )
    }

    /// 构建某索引的待播单元：磁盘缓存 → 离线语音包 → 云端 TTS → 系统 AVSpeech。
    /// 命中磁盘缓存直接播放（零合成），这是消除重复合成与后台退出的核心。
    private func buildPrepared(_ idx: Int) async -> PreparedUnit? {
        let text: String
        let segId: String
        let gender: Gender
        switch mode {
        case .segments:
            guard segments.indices.contains(idx) else { return nil }
            text = segments[idx].text
            segId = segments[idx].characterId ?? ""
            gender = roleGenders[segId] ?? .neutral
        case .plain:
            guard plainChunks.indices.contains(idx) else { return nil }
            text = plainChunks[idx]
            segId = ""
            gender = .neutral
        }
        let processed = applyCustomRules(text)
        // 手工指定「系统声」的角色：跳过离线/云端，让 roleVoices 真正生效
        if !segId.isEmpty, manualSystemVoiceIds.contains(segId) {
            return .utterance(buildUtterance(for: idx, text: processed))
        }
        // ① 查磁盘缓存——前台/后台都查。读磁盘几乎不耗 CPU，后台仍能用已合成过的离线音色，
        //    这是「合成一次、永久复用」的闭环，避免每次重新合成（用户明确指出的问题）。
        let sig = voiceSignature
        if let cached = AudioCache.shared.data(documentId: currentDocumentId, text: processed, voiceSig: sig) {
            return .audio(cached, fallback: processed, notice: nil)
        }
        // ② 缓存未命中 + 后台：绝不启动新合成（真机日志证实后台合成被 CPU 节流拖到 20 秒/段、
        //    持续占用会被系统强杀），走系统声；回前台或下次再读时缓存仍在。
        guard isSceneActive else {
            return .utterance(buildUtterance(for: idx, text: processed))
        }
        // ③ 前台未命中：合成（手动离线包 → 自动离线包 → 云端），成功即写入磁盘缓存。
        // 手工指定离线包：在 @MainActor 上下文读取映射，合成闭包只接收值类型参数，
        // 避免 offlineProvider 闭包跨 actor 读取播放器状态造成预取任务挂起。
        if !segId.isEmpty, let manual = manualOfflinePacks[segId],
           let synth = manualOfflineSynth,
           let data = await synth(processed, manual.packId, manual.sid, rate) {
            AudioCache.shared.store(documentId: currentDocumentId, text: processed, voiceSig: sig, data: data)
            return .audio(data, fallback: processed, notice: nil)
        }
        if let offlineProvider, let data = await offlineProvider(processed, gender, segId) {
            AudioCache.shared.store(documentId: currentDocumentId, text: processed, voiceSig: sig, data: data)
            return .audio(data, fallback: processed, notice: "离线语音包合成失败，已回退")
        }
        if let cloudProvider, let data = await cloudProvider(processed) {
            AudioCache.shared.store(documentId: currentDocumentId, text: processed, voiceSig: sig, data: data)
            return .audio(data, fallback: processed, notice: nil)
        }
        return .utterance(buildUtterance(for: idx, text: processed))
    }

    /// 消费一个已准备好的单元（设置高亮/进度并播放）。
    private func consumePrepared(_ unit: PreparedUnit, raw: String, idx: Int) {
        currentSegmentIndex = idx
        speakingRawText = raw
        nowSpeakingText = raw
        onIndexChange?(idx, mode == .segments)
        updateNowPlaying()
        switch unit {
        case .audio(let data, let fallback, let notice):
            playAudioData(data, fallbackText: fallback, notice: notice)
        case .utterance(let u):
            speakUtterance(u)
        }
    }

    /// 预构建系统 TTS 的 AVSpeechUtterance（与 speakLocal 一致，但按指定索引取角色/情绪），
    /// 以便预取段在播放前就完成构建，避免每段切换时的构建延迟。
    private func buildUtterance(for idx: Int, text: String) -> AVSpeechUtterance {
        var content = text
        // 段间无固有延迟：此前每段固定 0.06s，连读时积累成明显停顿。
        // 只有用户显式设置了 paragraphPause/chapterPause 或段落带停顿标记时才停顿。
        var postDelay: TimeInterval = 0
        // 章节开头（第X章/回/卷）→ 章节间停顿；段落末尾标记 → 段落间停顿
        let isChapterStart = content.range(of: #"^\s*第[一二三四五六七八九十百千0-9]+[章回卷]"#,
                                           options: .regularExpression) != nil
        if content.hasSuffix(TextChunker.paragraphBreakMarker) {
            content.removeLast()
            postDelay = paragraphPause
        }
        if isChapterStart { postDelay = max(postDelay, chapterPause) }
        let utterance = AVSpeechUtterance(string: content)
        utterance.postUtteranceDelay = postDelay
        let internalRate = rate * Self.rateScale
        // 音量统一为最大：不同系统声音本身响度不同，情绪音量浮动会造成「一时大一时小」，全部固定 1.0
        utterance.volume = 1.0
        switch mode {
        case .segments:
            guard segments.indices.contains(idx) else {
                utterance.voice = voiceForText(text) ?? defaultVoice
                utterance.rate = internalRate
                return utterance
            }
            let seg = segments[idx]
            if let id = seg.characterId, let v = roleVoices[id] {
                utterance.voice = v
            } else {
                utterance.voice = voiceForText(seg.text) ?? defaultVoice
            }
            let prosody = seg.emotion.prosody(baseRate: internalRate)
            utterance.rate = prosody.rate
            // 音高 = 情绪音高 × 角色音高补偿（性别区分），限制在引擎允许范围
            let rolePitch = rolePitches[seg.characterId ?? ""] ?? 1.0
            utterance.pitchMultiplier = min(max(prosody.pitch * rolePitch, 0.5), 2.0)
        case .plain:
            // 分声关闭 = 旁白单人朗读：固定使用旁白声（defaultVoice），
            // 不再按文本语言自动切声（voiceForText），全程只有一个声音。
            utterance.voice = defaultVoice
            utterance.rate = internalRate
        }
        return utterance
    }

    /// 用内存中的音频数据（WAV/MP3 等）播放本段。
    private func playAudioData(_ data: Data, fallbackText: String, notice: String?) {
        // 前置校验：AVAudioPlayer(data:) 对畸形 WAV 可能抛「不可捕获的 NSException」直接令进程 abort，
        // 因此只把结构合法的 WAV 交给它；非法数据一律回退本地合成，避免「几秒后闪退」。
        guard Self.wavHeaderOK(data) else {
            AppLogger.log("playAudioData BAD WAV fallback to synth")
            if let notice { onCloudFallback?() }
            speakLocal(fallbackText)
            return
        }
        do {
            // 单通道互斥：启动离线/云端 WAV 前必须先停掉系统声。
            // 否则此前因预取未命中/看门狗/回退而启动的 AVSpeechSynthesizer 会继续念，
            // 与 AVAudioPlayer 一起形成「两个声音同时播放」。
            synth.stopSpeaking(at: .immediate)
            VoicePreviewer.shared.stop()   // 试听残留必须与主朗读互斥
            currentUtterance = nil
            // 覆盖旧播放器前先停掉并摘除 delegate：
            // 旧实例的 didFinish 回调若延迟到达，会走 audioPlayerDidFinishPlaying→advance，
            // 与新段重复推进/串音；delegate 未摘除时旧对象还可能被回调访问。
            audioPlayer?.stop()
            audioPlayer?.delegate = nil
            let p = try AVAudioPlayer(data: data)
            p.delegate = self
            audioPlayer = p
            p.play()
        } catch {
            if let notice { onCloudFallback?() }
            speakLocal(fallbackText)
        }
    }

    /// 快速校验 WAV 头部是否结构合法（RIFF/WAVE + 能找到 data 块且声明长度不超出文件）。
    /// 仅做防御性预检，不解析音频内容；任何异常一律判为不合法。
    private static func wavHeaderOK(_ data: Data) -> Bool {
        guard data.count > 44 else { return false }
        guard data[0] == 0x52, data[1] == 0x49, data[2] == 0x46, data[3] == 0x46,   // RIFF
              data[8] == 0x57, data[9] == 0x41, data[10] == 0x56, data[11] == 0x45  // WAVE
        else { return false }
        var offset = 12
        var dataOffset = -1, dataSize = 0
        while offset + 8 <= data.count {
            let ck = String(data: data[offset..<offset + 4], encoding: .ascii) ?? ""
            let sz = Int(data[offset + 4]) | (Int(data[offset + 5]) << 8)
                      | (Int(data[offset + 6]) << 16) | (Int(data[offset + 7]) << 24)
            if ck == "data" { dataOffset = offset + 8; dataSize = sz; break }
            offset += 8 + sz + (sz & 1)
        }
        guard dataOffset > 0, dataSize > 0, dataOffset + dataSize <= data.count else { return false }
        return true
    }

    /// 本地合成（AVSpeechSynthesizer）。显示语速 × rateScale 换算为内部标度。
    /// 块尾带 "\n"（TextChunker 段落标记）→ 修剪并在读完后插入明显停顿，实现「按段停顿」。
    private func speakLocal(_ text: String) {
        speakUtterance(buildUtterance(for: currentIndex, text: text))
    }


    private func advance() {
        AppLogger.log("advance idx=\(currentIndex)→\(currentIndex + 1) isPlaying=\(isPlaying)")
        // 停止后仍可能收到上一次朗读的完成回调，此时不得推进下一段（否则表现为「停了又继续读」）
        guard isPlaying else { return }
        currentIndex += 1
        speakCurrent()
    }

    /// 离线/云端音频路径的段间停顿：按刚读完的段落文本判定（章节开头 → 章节停顿）。
    /// 普通段落无固有延迟（此前固定 0.06s 造成连读停顿），只有用户显式设置才停顿。
    private func pauseAfterCurrentSegment() -> TimeInterval {
        guard let raw = currentText() else { return 0 }
        // 与系统声路径一致：只认段首「第X章/回/卷」，避免段中提及章回名时误判成长停顿
        if raw.range(of: #"^\s*第[一二三四五六七八九十百千0-9]+[章回卷]"#, options: .regularExpression) != nil {
            return max(paragraphPause, chapterPause)
        }
        return 0
    }
}

extension TTSPlayer: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            // 不校验 utterance 实例身份：AVSpeechSynthesizer 可能包装/替换实例，=== 严格比较
            // 会误杀正常完成回调，导致切章后 advance 永不执行 → 流水线卡死十几分钟。
            // 旧 stop 回调的误推进由 advance() 内的 isPlaying + 代次机制兜底。
            if self.currentUtterance === utterance { self.currentUtterance = nil }
            self.advance()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            // stop/切章引发的取消：清掉对旧 utterance 的引用，不推进流水线。
            if self.currentUtterance === utterance { self.currentUtterance = nil }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       willSpeakRangeOfSpeechString characterRange: NSRange,
                                       utterance: AVSpeechUtterance) {
        // 当前句内高亮由 UI 基于 currentSegmentIndex 处理，这里仅占位。
    }
}

extension TTSPlayer: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            // 离线/云端音频没有 postUtteranceDelay，按刚读完的段落在推进前补停顿
            let d = self.pauseAfterCurrentSegment()
            if d > 0.05 {
                try? await Task.sleep(nanoseconds: UInt64(d * 1_000_000_000))
            }
            self.advance()
        }
    }
}
