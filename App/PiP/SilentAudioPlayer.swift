import AVFoundation
import Foundation

/// 画中画在 iOS 上必须由「正在播放的音频会话」保活。
/// 我们循环播放一段完全静音的 WAV，音量 0，用户听不到任何声音，
/// 但系统认为 App 正在播放音频，切到别的 App 后 PiP 不会被立刻回收。
final class SilentAudioPlayer {
    private var player: AVAudioPlayer?

    func start() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try session.setActive(true)

        let data = makeSilentWAV(seconds: 2)
        let audio = try AVAudioPlayer(data: data, fileTypeHint: AVFileType.wav.rawValue)
        audio.numberOfLoops = -1
        audio.volume = 0
        audio.prepareToPlay()
        audio.play()
        player = audio
    }

    func stop() {
        player?.stop()
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 生成一个标准 44-byte 头的 16bit / 44.1kHz / 单声道 PCM WAV，数据区全零
    private func makeSilentWAV(seconds: Int) -> Data {
        let sampleRate: UInt32 = 44_100
        let channelCount: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let blockAlign = channelCount * (bitsPerSample / 8)
        let byteRate = sampleRate * UInt32(blockAlign)
        let dataSize = UInt32(seconds) * byteRate

        var data = Data()
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: Array("RIFF".utf8))
        appendLE(UInt32(36) + dataSize)
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        appendLE(UInt32(16))              // fmt chunk 长度
        appendLE(UInt16(1))               // PCM
        appendLE(channelCount)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: Array("data".utf8))
        appendLE(dataSize)
        data.append(Data(count: Int(dataSize)))   // 全零 = 静音
        return data
    }
}
