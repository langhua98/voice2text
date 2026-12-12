import AVFoundation
import CoreMotion
import MediaPlayer
import UIKit

/// 手机扣在桌上 / 拿起来：一直听的时候扣下就暂停，拿起来接着听
final class FlipWatcher {
    var onFaceDown: () -> Void = {}
    var onPickUp: () -> Void = {}

    private let motion = CMMotionManager()
    private var faceDown = false

    var available: Bool { motion.isDeviceMotionAvailable }

    func start() {
        guard motion.isDeviceMotionAvailable, !motion.isDeviceMotionActive else { return }
        faceDown = false
        motion.deviceMotionUpdateInterval = 0.25   // 一秒 4 次够用，省电
        motion.startDeviceMotionUpdates(to: .main) { [weak self] m, _ in
            guard let self, let g = m?.gravity else { return }
            // 屏幕朝下平放：重力在 z 轴正方向
            if !self.faceDown && g.z > 0.85 {
                self.faceDown = true
                self.onFaceDown()
            } else if self.faceDown && g.z < 0.4 {
                self.faceDown = false
                self.onPickUp()
            }
        }
    }

    func stop() {
        if motion.isDeviceMotionActive { motion.stopDeviceMotionUpdates() }
        faceDown = false
    }
}

/// AirPods / 有线耳机：捏一下耳机柄（或按耳机上的播放键）开始说，再捏一下结束。
/// 苹果只把耳机按键交给"正在播放"的 App，所以开着时会循环播放一段没声音的音频；
/// App 在后台也能用，手机可以放口袋里。实验功能：比平时费电。
final class HeadsetControl {
    var onToggle: () -> Void = {}
    private(set) var active = false
    private var player: AVAudioPlayer?

    func start() {
        guard !active else { return }
        let s = AVAudioSession.sharedInstance()
        do {
            try s.setCategory(.playAndRecord, mode: .default, options: [.allowBluetooth, .defaultToSpeaker])
            try s.setActive(true)
        } catch {
            return
        }
        if player == nil {
            player = try? AVAudioPlayer(data: HeadsetControl.silentWav())
            player?.numberOfLoops = -1
            player?.volume = 0
        }
        player?.play()
        UIApplication.shared.beginReceivingRemoteControlEvents()
        let c = MPRemoteCommandCenter.shared()
        for cmd in [c.togglePlayPauseCommand, c.playCommand, c.pauseCommand] {
            cmd.isEnabled = true
            cmd.addTarget { [weak self] _ in
                self?.onToggle()
                return .success
            }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: "语音输入",
            MPMediaItemPropertyArtist: "捏一下耳机开始/结束说话",
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
        ]
        active = true
    }

    func stop() {
        guard active else { return }
        active = false
        player?.stop()
        let c = MPRemoteCommandCenter.shared()
        for cmd in [c.togglePlayPauseCommand, c.playCommand, c.pauseCommand] { cmd.removeTarget(nil) }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        UIApplication.shared.endReceivingRemoteControlEvents()
    }

    /// 1 秒没声音的 WAV（8kHz 16 位单声道）
    private static func silentWav() -> Data {
        let rate: UInt32 = 8000, samples: UInt32 = 8000
        let dataBytes = samples * 2
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append("RIFF".data(using: .ascii)!); u32(36 + dataBytes)
        d.append("WAVE".data(using: .ascii)!)
        d.append("fmt ".data(using: .ascii)!); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(dataBytes)
        d.append(Data(count: Int(dataBytes)))
        return d
    }
}
