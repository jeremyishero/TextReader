import SwiftUI
import AVFoundation
import CoreLogic

struct SettingsView: View {
    @EnvironmentObject var settings: AppSettings
    @EnvironmentObject var countdown: CountdownManager
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var offlineMgr = OfflineTTSManager.shared
    @State private var showPackImporter = false
    @State private var showLogPreview = false    // 日志预览默认折叠，避免进设置页就同步读全文卡死
    @State private var packImportMsg: String? = nil
    /// 已安装包列表缓存：installedPacks() 是磁盘扫描，Form 多行渲染会反复求值，故只在
    /// 视图出现 / 安装状态版本变化时刷新一次。
    @State private var installedPacksSnapshot: [VoicePackInfo] = []

    private func refreshInstalledPacks() {
        installedPacksSnapshot = offlineMgr.installedPacks()
    }

    private static var appVersion: String {
        let v = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let b = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(v) (\(b))"
    }

    // speechVoices() 全量枚举较慢，必须静态缓存一次（与 AnalysisView/TTSPlayer 一致）。
    // 此前每次 body 求值都枚举，是设置页卡顿的原因之一。
    private static let allVoices = AVSpeechSynthesisVoice.speechVoices()
    private var zhHansVoices: [AVSpeechSynthesisVoice] {
        // 白名单：只保留 Tingting（其余 zh-CN 系统声念中文口音生硬，用户要求去掉）；
        // 设备上没有 Tingting 时原样显示（防呆）。
        TTSPlayer.keepTingting(Self.allVoices.filter { $0.language.hasPrefix("zh-CN") })
    }
    private var zhHantVoices: [AVSpeechSynthesisVoice] {
        Self.allVoices.filter {
            $0.language.hasPrefix("zh-TW") || $0.language.hasPrefix("zh-HK") || $0.language.hasPrefix("zh-Hant")
        }
    }
    private var enVoices: [AVSpeechSynthesisVoice] {
        Self.allVoices.filter { $0.language.hasPrefix("en") }
    }

    /// 从 zip 导入的自定义包（id 不在静态 packs 表里）。
    private var importedPacks: [VoicePackInfo] {
        installedPacksSnapshot.filter { p in
            !OfflineTTSManager.packs.contains { $0.id == p.id }
        }
    }

    /// 「旁白声音」统一选择器的桥接绑定：
    ///   ""               → 系统默认声（voiceZhHans=nil，narrationOfflinePackId=""）
    ///   "sys:<id>"       → 简体中文系统声（写 voiceZhHans）
    ///   "offline:<pack>" → 离线语音包（写 narrationOfflinePackId）
    /// 两个底层存储字段保持不变，播放链路（ReadingView）无需改动。
    private var narrationChoice: Binding<String> {
        let zhIds = Set(zhHansVoices.map { $0.identifier })
        return Binding(
            get: {
                if !settings.narrationOfflinePackId.isEmpty {
                    return "offline:" + settings.narrationOfflinePackId
                }
                if let id = settings.voiceZhHans, zhIds.contains(id) {
                    return "sys:" + id
                }
                return ""
            },
            set: { v in
                if v.hasPrefix("offline:") {
                    settings.narrationOfflinePackId = String(v.dropFirst("offline:".count))
                    settings.voiceZhHans = nil
                } else if v.hasPrefix("sys:") {
                    settings.voiceZhHans = String(v.dropFirst("sys:".count))
                    settings.narrationOfflinePackId = ""
                } else {
                    settings.voiceZhHans = nil
                    settings.narrationOfflinePackId = ""
                }
            }
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("版本") {
                    HStack {
                        Text("当前版本")
                        Spacer()
                        Text(Self.appVersion).foregroundColor(.secondary)
                    }
                    Text("回退版本需在电脑端用侧载工具（如 Sideloadly / 爱思助手）重新安装对应的 IPA。iOS 系统不允许 App 自行安装其它应用，因此无法在 App 内直接切换版本。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Section("崩溃日志（供排查闪退）") {
                    if let report = CrashReporter.lastReport() {
                        ScrollView {
                            Text(report)
                                .font(.caption)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        .frame(maxHeight: 260)
                        Button("清除日志") { CrashReporter.clear() }
                            .font(.caption)
                        Text("若遇「播放后闪退」，请打开本页，把上方文字复制/截图发开发者，即可定位崩溃堆栈。")
                            .font(.caption2).foregroundColor(.secondary)
                    } else {
                        Text("暂无崩溃记录。")
                            .font(.caption).foregroundColor(.secondary)
                    }
                }

                Section("朗读日志（供排查后台自动退出）") {
                    Text("记录播放/中断/合成/进入后台等事件。若遇「读着读着自动退出」，请点导出把日志发给开发者。")
                        .font(.caption2).foregroundColor(.secondary)
                    // 默认折叠：日志可能上万行，body 里同步读整文件+巨型 Text 渲染会卡死设置页。
                    // 只在展开时读取，且只显示末尾 200 行（排查退出只需最后一刻的记录）。
                    Button(showLogPreview ? "收起日志预览" : "展开日志预览（末尾200行）") {
                        showLogPreview.toggle()
                    }
                    .buttonStyle(.bordered)
                    if showLogPreview {
                        ScrollView {
                            Text(AppLogger.shared.tailText(lines: 200))
                                .font(.caption2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        .frame(maxHeight: 180)
                    }
                    HStack {
                        // ShareLink：SwiftUI 原生分享，不会像 UIActivityViewController 当 sheet 内容那样
                        // 把设置页一起 dismiss（用户实测点导出直接退出设置页）。
                        ShareLink(item: AppLogger.shared.logURL) {
                            Label("导出朗读日志", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.bordered)
                        Button("清除日志") { AppLogger.shared.clear() }
                            .buttonStyle(.bordered)
                    }
                }

                Section("默认语速") {
                    Slider(value: $settings.defaultRate, in: 0.5...3.0, step: 0.25)
                    HStack {
                        Text(String(format: "当前：%.2f×（1.0 = 正常人语速）", settings.defaultRate))
                        Spacer()
                        Button("重置 1.0×") { settings.defaultRate = 1.0 }
                            .controlSize(.small)
                    }
                    Text("0.5 起步，0.25 一档：0.5 / 0.75 / 1.0 / 1.25 / 1.5 / 1.75 / 2.0 / 2.25 / 2.5 / 2.75 / 3.0")
                        .font(.caption2).foregroundColor(.secondary)
                }

                Section("朗读倒计时") {
                    Stepper(value: $settings.countdownMinutes, in: 0...360, step: 1) {
                        if settings.countdownMinutes == 0 {
                            Text("倒计时：关闭")
                        } else {
                            Text("倒计时：\(settings.countdownMinutes) 分钟")
                        }
                    }
                    .onChange(of: settings.countdownMinutes) { _ in countdown.settingsChanged() }
                    Text("开始朗读后计时；到点自动停止朗读并退到后台。0 = 不启用，1–360 分钟。")
                        .font(.caption2).foregroundColor(.secondary)
                    HStack(spacing: 8) {
                        ForEach([0, 15, 30, 60, 120], id: \.self) { m in
                            Button(m == 0 ? "关闭" : "\(m)分") {
                                settings.countdownMinutes = m
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .onChange(of: settings.countdownMinutes) { _ in countdown.settingsChanged() }
                }

                Section("阅读背景色") {
                    ColorPicker("正文背景色", selection: Binding(
                        get: { Color(hex: settings.readingBgHex) },
                        set: { settings.readingBgHex = $0.hexString }))
                    HStack {
                        Text("当前：#\(settings.readingBgHex)")
                            .font(.caption).foregroundColor(.secondary)
                        Spacer()
                        Button("恢复护眼黄绿") { settings.readingBgHex = "C7EDCC" }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    Text("默认 #C7EDCC（防近视黄绿色）。仅影响小说正文背景，不影响其它页面。")
                        .font(.caption2).foregroundColor(.secondary)
                }

                Section("段落 / 章节停顿") {
                    HStack {
                        Text("段落间")
                        Spacer()
                        Text(String(format: "%.2f 秒", settings.paragraphPause))
                            .font(.callout.monospacedDigit())
                    }
                    Slider(value: $settings.paragraphPause, in: 0...5, step: 0.25)
                    HStack {
                        Text("章节间（第X章/回/卷 处）")
                        Spacer()
                        Text(String(format: "%.2f 秒", settings.chapterPause))
                            .font(.callout.monospacedDigit())
                    }
                    Slider(value: $settings.chapterPause, in: 0...10, step: 0.25)
                    Text("改动后从下一次开始朗读起生效；章节间停顿仅在段首为「第X章/回/卷」时使用。")
                        .font(.caption2).foregroundColor(.secondary)
                }

                Section {
                    Picker("旁白声音", selection: narrationChoice) {
                        Text("系统默认声").tag("")
                        ForEach(zhHansVoices, id: \.identifier) { v in
                            Text(v.name + "（系统）").tag("sys:" + v.identifier)
                        }
                        ForEach(installedPacksSnapshot) { pack in
                            Text(pack.displayName + "（离线包）").tag("offline:" + pack.id)
                        }
                    }
                    if !settings.narrationOfflinePackId.isEmpty {
                        let staticMulti = OfflineTTSManager.packs.first(where: { $0.id == settings.narrationOfflinePackId })?.gender == "多音色"
                        let importedMulti = settings.offlinePackGenders[settings.narrationOfflinePackId] == "multi"
                        if staticMulti || importedMulti {
                            TextField("说话人编号（多音色包，如 0 / 1 / 2）", value: $settings.narrationOfflineSID, format: .number)
                                .keyboardType(.numberPad)
                                .autocorrectionDisabled()
                        }
                    }
                    Text("这里同时可选系统声（简体中文只保留 Tingting）与离线导入的语音包；选离线包后，旁白（叙述部分）将用它朗读。需先「启用离线语音包朗读」并下载/导入该包。")
                        .font(.caption).foregroundColor(.secondary)
                } header: {
                    Text("旁白声音（系统声 + 离线包 · 已合一）")
                }

                Section {
                    roleVoiceRow("主角①", packId: $settings.protagonist1PackId, sid: $settings.protagonist1SID)
                    roleVoiceRow("主角②", packId: $settings.protagonist2PackId, sid: $settings.protagonist2SID)
                    roleVoiceRow("配角①", packId: $settings.supporting1PackId, sid: $settings.supporting1SID)
                    roleVoiceRow("配角②", packId: $settings.supporting2PackId, sid: $settings.supporting2SID)
                    Text("按角色重要度自动分配：主角①/② 分配给最重要的两个主角，配角①/② 分配给最重要的两个配角。选「不指定」则沿用原有声音分配。角色面板里手动指定的声音优先级更高。选离线包后需先下载/导入该包并启用离线朗读。")
                        .font(.caption).foregroundColor(.secondary)
                } header: {
                    Text("主角 / 配角声音（按重要度自动分配）")
                }

                Section {
                    voicePicker("声音", voices: zhHantVoices, selection: $settings.voiceZhHant)
                    Text("繁体内容（zh-TW / zh-HK）朗读时使用；未选择则用系统繁体默认声。")
                        .font(.caption).foregroundColor(.secondary)
                } header: {
                    Text("繁体中文声音")
                }

                Section {
                    voicePicker("声音", voices: enVoices, selection: $settings.voiceEn)
                    Toggle("自动切声（中英/简繁混排）", isOn: $settings.autoVoiceSwitch)
                    Text("开启后，每段朗读前自动判定文字语言并切换到对应声音（简体/繁体/英文）。")
                        .font(.caption).foregroundColor(.secondary)
                } header: {
                    Text("英文声音与混读切声")
                }

                Section("人名过滤名单（解析优化）") {
                    TextEditor(text: $settings.nameBlocklist)
                        .frame(minHeight: 80)
                        .autocorrectionDisabled()
                    Text("填入明确不是人名的词，用逗号、顿号、空格或换行分隔（如：很快，胡扯，安静）。解析时这些词将永远不被识别为角色。修改后需重新「整体解析」生效。")
                        .font(.caption).foregroundColor(.secondary)
                }

                Section("离线语音包（下载后免网络 · 推荐国内用户）") {
                    Toggle("启用离线语音包朗读", isOn: $settings.offlineTTSEnabled)
                    Text("下载到手机本地，完全离线合成，优先级高于云端 TTS。模型来自 sherpa-onnx 社区开放模型（国内经 hf-mirror 镜像下载）。")
                        .font(.caption).foregroundColor(.secondary)
                    if let diag = offlineMgr.lastOfflineError {
                        Text("⚠️ 离线合成诊断：" + diag)
                            .font(.caption)
                            .foregroundColor(.red)
                        Button("清除故障并重试") {
                            offlineMgr.resetOfflineFailures()
                            offlineMgr.lastOfflineError = nil
                        }
                        .font(.caption)
                    }
                    TextField("男声编号列表（逗号分隔，如 0,3,7）", text: $settings.offlineTTSMaleSIDs)
                        .font(.caption)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("女声编号列表（逗号分隔，如 1,2,5）", text: $settings.offlineTTSFemaleSIDs)
                        .font(.caption)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Text("多音色包（AISHELL3，174 人）朗读时：男角色依次轮转男声编号列表、女角色依次轮转女声编号列表——不同角色自动配不同声音。单音色包忽略编号。先下载并试听，把满意的男女声编号填进来（逗号分隔可填多个）。")
                        .font(.caption2).foregroundColor(.secondary)
                    Text("角色分配规则：男角色在「男声」包间轮转、女角色在「女声」包间轮转、中性角色在「男/女/中性声」包间交替轮转；某性别没有对应包时用多音色包按编号列表轮转。每个角色分配后固定不变，改标注或编号后下次朗读重新分配。若某个包试听后无法确定性别，可标注为「中性」，专门服务中性角色。")
                        .font(.caption2).foregroundColor(.secondary)
                    ForEach(OfflineTTSManager.packs) { pack in
                        packRow(pack)
                    }
                    // zip 导入的自定义包（id 不在静态表里）：单独列出，可标注性别/试听/设旁白/删除
                    if !importedPacks.isEmpty {
                        Text("已导入的语音包")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        ForEach(importedPacks) { pack in
                            packRow(pack)
                        }
                    }
                    Button {
                        showPackImporter = true
                    } label: {
                        Label("从文件导入语音包(.zip)", systemImage: "square.and.arrow.down")
                            .font(.caption)
                    }
                }

                Section("云端 TTS 备选通道（可选）") {
                    Toggle("启用云端 TTS", isOn: $settings.cloudTTSEnabled)
                    TextField("接口端点（OpenAI 兼容 /audio/speech）",
                              text: $settings.cloudTTSEndpoint)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    SecureField("API Key", text: $settings.cloudTTSApiKey)
                    TextField("模型（如 tts-1）", text: $settings.cloudTTSModel)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    TextField("音色（如 alloy / echo / nova）", text: $settings.cloudTTSVoice)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Text("开启后优先用云端合成（更自然），失败或离线时自动回退本地语音。文本内容将发送到你配置的接口。")
                        .font(.caption).foregroundColor(.secondary)
                }

                Section("云端 LLM 解析（可选 · 更高准确度）") {
                    Toggle("启用云端解析", isOn: $settings.cloudLLMEnabled)
                    TextField("接口端点（OpenAI 兼容 /chat/completions）",
                              text: $settings.cloudLLMEndpoint)
                        .keyboardType(.URL)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    SecureField("API Key", text: $settings.cloudLLMApiKey)
                    TextField("模型（如 gpt-4o-mini / deepseek-chat）", text: $settings.cloudLLMModel)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    Text("开启后，「整体解析」会先尝试调用云端大模型；文本内容将发送至你配置的接口。失败时自动回退本地引擎并以轻提示告知原因。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .task { refreshInstalledPacks() }
            .onChange(of: offlineMgr.revision) { _ in refreshInstalledPacks() }
            .fileImporter(
                isPresented: $showPackImporter,
                allowedContentTypes: [UTType(filenameExtension: "zip") ?? .zip, .data],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first { importPackFromURL(url) }
                case .failure(let error):
                    guard (error as? CocoaError)?.code != .userCancelled else { return }
                    packImportMsg = "打开文件选择器失败：" + error.localizedDescription
                }
            }
            .alert("语音包导入", isPresented: Binding(
                get: { packImportMsg != nil },
                set: { if !$0 { packImportMsg = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: {
                Text(packImportMsg ?? "")
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    /// 主角/配角声音行：只选离线包（保证按角色精确控制音色），多音色包可填说话人编号。
    @ViewBuilder
    private func roleVoiceRow(_ label: String, packId: Binding<String>, sid: Binding<Int>) -> some View {
        Picker(label, selection: packId) {
            Text("不指定").tag("")
            ForEach(installedPacksSnapshot) { pack in
                Text(pack.displayName + "（离线包）").tag(pack.id)
            }
        }
        if !packId.wrappedValue.isEmpty {
            let staticMulti = OfflineTTSManager.packs.first(where: { $0.id == packId.wrappedValue })?.gender == "多音色"
            let importedMulti = settings.offlinePackGenders[packId.wrappedValue] == "multi"
            if staticMulti || importedMulti {
                TextField("说话人编号", value: sid, format: .number)
                    .keyboardType(.numberPad)
                    .autocorrectionDisabled()
            }
        }
    }

    @ViewBuilder
    private func voicePicker(_ label: String, voices: [AVSpeechSynthesisVoice], selection: Binding<String?>, previewText: String = "你好，我是中国人") -> some View {
        HStack(spacing: 8) {
            Picker(label, selection: selection) {
                Text("系统默认").tag(String?.none)
                ForEach(voices, id: \.identifier) { v in
                    Text("\(v.name)（\(v.language)）").tag(String?.some(v.identifier))
                }
            }
            // 预听：选定前先听听这个声音的效果
            Button {
                // 白名单：旧配置存的其它 zh-CN identifier 忽略，预听回落到 Tingting
                let voice = selection.wrappedValue
                    .flatMap { AVSpeechSynthesisVoice(identifier: $0) }
                    .flatMap { TTSPlayer.isAllowedSystemVoice($0) ? $0 : nil }
                VoicePreviewer.shared.preview(voice)
                _ = previewText
            } label: {
                Image(systemName: "speaker.wave.2.fill")
                    .foregroundColor(.accentColor)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("预听\(label)")
        }
    }

    // MARK: 离线语音包行

    @ViewBuilder
    private func packRow(_ pack: VoicePackInfo) -> some View {
        // 读取 revision 建立刷新依赖：磁盘安装状态一变，该行立即重算
        let installed = offlineMgr.isInstalled(pack.id) && offlineMgr.revision >= 0
        let isCurrent = settings.offlineTTSEnabled && settings.offlineTTSPackId == pack.id
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(pack.displayName)
                    if isCurrent {
                        Text("使用中")
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.15))
                            .foregroundColor(.accentColor)
                            .cornerRadius(4)
                    }
                    // 连续 3 次合成失败的音色标记为无效，提示用户该音色不可用（可点清除故障重试）
                    if offlineMgr.invalidPackIds.contains(pack.id) {
                        Text("无效")
                            .font(.caption2)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.red.opacity(0.15))
                            .foregroundColor(.red)
                            .cornerRadius(4)
                    }
                }
                Text(pack.repo.isEmpty
                     ? "\(pack.gender) · 从 zip 导入"
                     : "\(pack.gender) · 约 \(pack.sizeMB)MB")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                // 性别标注：决定该包进入哪个性别池（女声池/男声池/中性声池/多音色）
                if installed {
                    Picker("性别标注", selection: Binding(
                        // 未标注的包（尤其 zip 导入包）显示其自动分配时的默认性别，避免 UI 与实行为不一致
                        get: { settings.offlinePackGenders[pack.id]
                               ?? OfflineTTSManager.defaultGender(for: pack.id) },
                        set: { newValue in
                            settings.offlinePackGenders[pack.id] = newValue
                            offlineMgr.resetAssignments()
                        }
                    )) {
                        Text("标注：女声").tag("female")
                        Text("标注：男声").tag("male")
                        Text("标注：中性").tag("neutral")
                        Text("标注：多音色").tag("multi")
                        Text("标注：不参与").tag("")
                    }
                    .font(.caption2)
                    .pickerStyle(.menu)
                }
                if offlineMgr.downloading.contains(pack.id) {
                    ProgressView(value: offlineMgr.progress[pack.id] ?? 0)
                        .progressViewStyle(.linear)
                }
            }
            Spacer()
            if let err = offlineMgr.errors[pack.id] {
                Text(err)
                    .font(.caption2)
                    .foregroundColor(.red)
                    .frame(maxWidth: 130, alignment: .trailing)
            }
            if offlineMgr.downloading.contains(pack.id) {
                Text("\(Int((offlineMgr.progress[pack.id] ?? 0) * 100))%")
                    .font(.caption.monospacedDigit())
                    .foregroundColor(.secondary)
            } else if installed {
                // 预听：女声编号 / 男声编号（多音色包有效；单音色包两键同声）
                Button {
                    previewOfflinePack(pack, gender: .female)
                } label: {
                    Image(systemName: "speaker.wave.2.fill")
                        .foregroundColor(.accentColor)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("女声试听")
                Button {
                    previewOfflinePack(pack, gender: .male)
                } label: {
                    Image(systemName: "person.wave.2.fill")
                        .foregroundColor(.accentColor)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("男声试听")
                // 启用 / 停用（多包轮转模式下不再需要单独启用，保留用于主旁白声指定）
                Button(isCurrent ? "停用" : "设为旁白") {
                    settings.offlineTTSPackId = isCurrent ? "" : pack.id
                    settings.offlineTTSEnabled = !isCurrent
                }
                .font(.caption)
                .buttonStyle(.bordered)
                // 删除
                Button {
                    offlineMgr.deletePack(pack.id)
                    if settings.offlineTTSPackId == pack.id {
                        settings.offlineTTSPackId = ""
                        settings.offlineTTSEnabled = false
                    }
                } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                        .foregroundColor(.red)
                }
                .buttonStyle(.borderless)
            } else {
                Button("下载") {
                    settings.offlineTTSPackId = pack.id   // 预选：装完即用
                    settings.offlineTTSEnabled = true
                    offlineMgr.download(pack)
                }
                .font(.caption)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.vertical, 2)
    }

    /// 从本地 zip 导入语音包（电脑代下后隔空投送/文件 App 传输）
    private func importPackFromURL(_ url: URL) {
        if let err = offlineMgr.importPackZip(from: url) {
            packImportMsg = "导入失败：" + err
        } else {
            packImportMsg = "导入成功！可在下方「已导入的语音包」标注性别（进入自动分配池）、选作旁白，或到「解析结果 → 角色」里给指定角色单独选用。"
        }
    }

    /// 用离线语音包按性别编号列表的第一个合成试听（多音色包换列表第一个值再试听可挑音色）
    private func previewOfflinePack(_ pack: VoicePackInfo, gender: Gender) {
        Task {
            let sidList = gender == .male
                ? settings.offlineTTSMaleSIDs.split(separator: ",").compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
                : settings.offlineTTSFemaleSIDs.split(separator: ",").compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
            if let wav = await offlineMgr.synthesizePreview(
                text: "你好，我是中国人",
                packId: pack.id,
                sid: sidList.first ?? (gender == .male ? 0 : 1),
                speed: 1.0
            ) {
                VoicePreviewer.shared.playAudio(wav)
            } else {
                // 离线合成无可用音频时回退系统声试听，避免点击无反应
                VoicePreviewer.shared.preview(nil)
            }
        }
    }
}
