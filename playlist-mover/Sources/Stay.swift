import AVFoundation

/// Keeps the app running while it moves playlists and the person is in another app or the screen is off. iOS lets an
/// app that plays audio run on, so this plays silence, mixed with whatever else is playing.
@MainActor
final class Stay {
    private var player: AVAudioPlayer?
    private var watch: [NSObjectProtocol] = []
    var playing: Bool { player?.isPlaying == true }

    /// Whether the app will run on.
    @discardableResult
    func start() -> Bool {
        guard player == nil else { return playing }
        player = try? AVAudioPlayer(data: Self.silence)
        player?.numberOfLoops = -1
        play()
        // A call or an alarm stops the player, and so does the system's audio starting over.
        watch = [AVAudioSession.interruptionNotification, AVAudioSession.mediaServicesWereResetNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] n in
                let kind = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                if kind == AVAudioSession.InterruptionType.began.rawValue { return }
                MainActor.assumeIsolated {
                    guard let self, self.player != nil else { return }
                    if name == AVAudioSession.mediaServicesWereResetNotification { self.stop(); self.start() } else { self.play() }
                }
            }
        }
        return playing
    }
    func stop() {
        guard player != nil else { return }
        watch.forEach(NotificationCenter.default.removeObserver); watch = []
        player?.stop(); player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
    private func play() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: .mixWithOthers)
        try? AVAudioSession.sharedInstance().setActive(true)
        player?.play()
    }

    /// Ten seconds of 8 kHz mono 16-bit silence, as a WAV file.
    static let silence: Data = {
        func le<T: FixedWidthInteger>(_ n: T) -> Data { withUnsafeBytes(of: n.littleEndian) { Data($0) } }
        let bytes: UInt32 = 8000 * 2 * 10
        var d = Data("RIFF".utf8) + le(36 + bytes) + Data("WAVEfmt ".utf8)
        d += le(UInt32(16)) + le(UInt16(1)) + le(UInt16(1)) + le(UInt32(8000))
        d += le(UInt32(16000)) + le(UInt16(2)) + le(UInt16(16)) + Data("data".utf8) + le(bytes)
        return d + Data(count: Int(bytes))
    }()
}
