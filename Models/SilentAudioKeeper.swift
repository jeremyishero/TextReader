import Foundation
import AVFoundation

/// 静音保活：朗读期间循环播放一段无声 WAV，让 iOS 认定 App 正在播放音频，
/// 从而在锁屏 / 控制中心 / 灵动岛显示「正在播放」卡片并可控制。
/// AVSpeechSynthesizer（系统 TTS）自身不会触发该卡片，必须借助一个真实的音频输出。
final class SilentAudioKeeper {
    private var player: AVAudioPlayer?
    private let silentData: Data

    init() {
        silentData = Self.makeSilentWAV(duration: 1.0, sampleRate: 22050)
    }

    /// 开始保活（幂等）。确保音频会话已激活为 .playback 后循环播放静音。
    func start() {
        guard player == nil else { return }
        let session = AVAudioSession.sharedInstance()
        // 用 .mixWithOthers 而非 .duckOthers：后者会压制同一会话里的 AVSpeechSynthesizer，
        // 可能导致系统 TTS 读不出声、didFinish 不触发 → 表现为重新起播后卡住。
        if session.category != .playback {
            do {
                try session.setCategory(.playback, options: [.mixWithOthers])
            } catch {
                AppLogger.log("SilentAudioKeeper 设置音频会话失败: \(error.localizedDescription)")
                return
            }
        }
        do {
            try session.setActive(true)
        } catch {
            AppLogger.log("SilentAudioKeeper 激活音频会话失败: \(error.localizedDescription)")
            return
        }
        guard let p = try? AVAudioPlayer(data: silentData) else { return }
        p.numberOfLoops = -1          // 无限循环（1 秒静音，循环无感知）
        p.volume = 0.0                // 双重保险：即使数据异常也不出声
        p.prepareToPlay()
        p.play()
        player = p
    }

    func pause() { player?.pause() }
    func resume() { player?.play() }
    func stop() {
        player?.stop()
        player = nil
    }

    /// 生成一段全 0 的 PCM 静音 WAV（16-bit mono）。44 字节头 + 采样数据。
    private static func makeSilentWAV(duration: TimeInterval, sampleRate: Int) -> Data {
        let frames = Int(Double(sampleRate) * duration)
        let dataSize = frames * 2      // 16-bit mono = 2 字节/帧
        var d = Data()
        d.append(contentsOf: Array("RIFF".utf8))
        d.append(contentsOf: UInt32(36 + dataSize).littleEndianBytes)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8))
        d.append(contentsOf: UInt32(16).littleEndianBytes)          // fmt chunk 长度
        d.append(contentsOf: UInt16(1).littleEndianBytes)           // PCM
        d.append(contentsOf: UInt16(1).littleEndianBytes)           // 单声道
        d.append(contentsOf: UInt32(sampleRate).littleEndianBytes)
        d.append(contentsOf: UInt32(sampleRate * 2).littleEndianBytes) // byteRate
        d.append(contentsOf: UInt16(2).littleEndianBytes)           // blockAlign
        d.append(contentsOf: UInt16(16).littleEndianBytes)          // bitsPerSample
        d.append(contentsOf: Array("data".utf8))
        d.append(contentsOf: UInt32(dataSize).littleEndianBytes)
        d.append(contentsOf: [UInt8](repeating: 0, count: dataSize))
        return d
    }
}

private extension FixedWidthInteger {
    var littleEndianBytes: [UInt8] {
        var v = self.littleEndian
        return withUnsafeBytes(of: &v) { Array($0) }
    }
}
