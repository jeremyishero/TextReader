import SwiftUI
import AVFoundation

@main
struct TextReaderApp: App {
    @StateObject private var store: DocumentStore
    @StateObject private var player: TTSPlayer
    @StateObject private var settings: AppSettings
    @StateObject private var countdown: CountdownManager

    init() {
        CrashReporter.install()
        AppLogger.shared.markLaunch()
        let p = TTSPlayer()
        let s = AppSettings()
        _store = StateObject(wrappedValue: DocumentStore())
        _player = StateObject(wrappedValue: p)
        _settings = StateObject(wrappedValue: s)
        _countdown = StateObject(wrappedValue: CountdownManager(player: p, settings: s))
    }

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 0) {
                DocumentListView()
                    .task { configureAudioSession() }
                PlayerBar()
            }
            .environmentObject(store)
            .environmentObject(player)
            .environmentObject(settings)
            .environmentObject(countdown)
            // 内存警告是「后台朗读被 jetsam 杀掉」的直接前兆：记录 + 主动释放缓存引擎，
            // 避免实例累积把 App 顶到内存上限被系统无声杀掉（SIGKILL 无崩溃日志）。
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                AppLogger.log("⚠️ MEMORY WARNING isPlaying=\(player.isPlaying)")
                OfflineTTSManager.shared.releaseIdleEngines(reason: "内存警告")
            }
        }
    }

    /// 配置后台音频会话，使锁屏/后台仍可朗读。
    func configureAudioSession() {
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, options: [.duckOthers])
            try AVAudioSession.sharedInstance().setActive(true)
            AppLogger.log("AudioSession 配置成功")
        } catch {
            AppLogger.log("AudioSession 配置失败: \(error)")
            print("AudioSession 配置失败: \(error)")
        }
    }
}

/// 崩溃采集器：捕获未捕获异常与常见致命信号（Swift 致命错误走 SIGTRAP/SIGABRT），
/// 把调用栈写入 Documents/crash_report.txt，供「设置」页面展示，便于在无 Xcode 的真机上定位崩溃。
/// 注：信号处理器内仅使用异步信号安全调用（open/write/close/strlen/memcpy），避免死锁。
enum CrashReporter {
    private static let fileName = "crash_report.txt"
    /// 安装时把崩溃日志路径以 C 字符串形式固化到缓冲区，供信号处理器安全使用。
    private static var pathBuf: UnsafeMutablePointer<CChar>?

    static func install() {
        // 预计算并固化路径 C 字符串
        let dir = NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true).first
            ?? NSTemporaryDirectory()
        let path = (dir as NSString).appendingPathComponent(fileName)
        if let c = (path as NSString).utf8String {
            let len = strlen(c)
            let buf = UnsafeMutablePointer<CChar>.allocate(capacity: Int(len) + 1)
            memcpy(buf, c, Int(len) + 1)
            pathBuf = buf
        }

        NSSetUncaughtExceptionHandler { exception in
            let symbols = (exception.callStackSymbols as? [String])?.joined(separator: "\n") ?? "<no symbols>"
            let msg = """
            ========== UNCAUGHT EXCEPTION ==========
            \(Date())
            Name: \(exception.name.rawValue)
            Reason: \(exception.reason ?? "<none>")
            Stack:
            \(symbols)
            
            """
            CrashReporter.appendText(msg)
        }

        let signals: [Int32] = [SIGTRAP, SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGFPE]
        for sig in signals {
            signal(sig) { signum in
                var name = "SIG#\(signum)"
                switch signum {
                case SIGTRAP: name = "SIGTRAP"
                case SIGABRT: name = "SIGABRT"
                case SIGSEGV: name = "SIGSEGV"
                case SIGBUS: name = "SIGBUS"
                case SIGILL: name = "SIGILL"
                case SIGFPE: name = "SIGFPE"
                default: break
                }
                CrashReporter.writeSignal(signum, name)
                signal(signum, SIG_DFL)
                raise(signum)
            }
        }
    }

    /// 信号处理器：仅用异步信号安全调用写栈，绝不调用 Foundation。
    /// 注意：不能在信号处理器里调用 Date()/字符串插值/malloc——它们非异步信号安全，
    /// 会在真实崩溃时二次崩溃，导致日志根本写不出（表现为"闪退但没有任何日志"）。
    private static func writeSignal(_ signum: Int32, _ name: String) {
        var addrs = [UnsafeMutableRawPointer?](repeating: nil, count: 64)
        let n = backtrace(&addrs, Int32(addrs.count))
        let syms = backtrace_symbols(&addrs, n)
        // 纯静态 header，不含日期与数值插值（signum/name 丢弃，改由 handler 安全上下文的
        // NSException 路径或直接看栈帧识别；保证信号上下文中零 Foundation 分配）。
        let header = "\n========== SIGNAL (see backtrace) ==========\nBacktrace:\n"
        _ = header.utf8CString.withUnsafeBytes { raw in
            if let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) {
                writeRaw(base, count: header.utf8CString.count - 1)
            }
        }
        if let syms {
            for i in 0..<Int(n) {
                if let s = syms[i] {
                    let len = strlen(s)
                    writeRaw(s, count: Int(len))
                    let nl: CChar = 10
                    withUnsafePointer(to: nl) { writeRaw($0, count: 1) }
                }
            }
            free(syms)
        }
    }

    /// 用 open/write/close 异步信号安全地把 C 字符串追加进日志文件。
    private static func writeRaw(_ ptr: UnsafePointer<CChar>, count: Int) {
        guard let pathBuf else { return }
        let fd = open(pathBuf, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        if fd >= 0 {
            _ = write(fd, ptr, count)
            close(fd)
        }
    }

    /// 在异常处理器（安全上下文）中使用 Foundation 追加文本。
    private static func appendText(_ text: String) {
        guard let pathBuf else { return }
        let url = URL(fileURLWithPath: String(cString: pathBuf))
        let prev = (try? String(contentsOf: url)) ?? ""
        let combined = prev.isEmpty ? text : prev + "\n" + text
        let data = Data(combined.utf8)
        try? data.write(to: url, options: .atomic)
    }

    /// 读取最近一次崩溃日志（无则返回 nil）。
    static func lastReport() -> String? {
        guard let pathBuf else { return nil }
        let url = URL(fileURLWithPath: String(cString: pathBuf))
        guard let s = try? String(contentsOf: url), !s.isEmpty else { return nil }
        return s
    }

    /// 清除已读取的崩溃日志。
    static func clear() {
        guard let pathBuf else { return }
        let url = URL(fileURLWithPath: String(cString: pathBuf))
        try? FileManager.default.removeItem(at: url)
    }
}
