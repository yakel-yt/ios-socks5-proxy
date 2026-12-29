//
//  BackgroundKeepAlive.swift
//  ProxyApp
//
//  Stock iOS (no jailbreak, no entitlements beyond what any App Store app
//  can request) suspends almost everything a few seconds after the screen
//  locks or the app backgrounds. There is no public, sanctioned "stay alive
//  forever in the background to run a proxy server" API -- the mechanisms
//  below are the same ones real shipping apps (VoIP walkie-talkie apps,
//  dictaphones, navigation apps) use to legitimately extend background time:
//
//    1. UIBackgroundModes "audio": hold an AVAudioSession in the
//       .playback category and keep a near-silent audio loop "playing".
//       This is Apple's own documented mechanism for apps that need to keep
//       running in the background (originally for background music/audio
//       apps) and is explicitly permitted by App Review when the app
//       genuinely uses audio continuously -- which is exactly what this is
//       doing to stay alive. It is the single most reliable keep-alive
//       mechanism on unmodified iOS.
//    2. A fallback UIBackgroundTask assertion, renewed continuously, to
//       survive the brief window before/if the audio session is ever
//       interrupted (e.g. a phone call).
//
//  IMPORTANT CAVEATS (be honest with the user, don't oversell this):
//  - This is a well-known gray area. Using the "audio" background mode for
//    something that is not actually audio playback is against the *spirit*
//    of Apple's guidelines even though it is technically how the mode has
//    long been used by utility/ambient-sound/pomodoro-timer apps. If you
//    plan to ever submit this to the App Store, Apple Review may reject it;
//    for ad-hoc sideloading (Sideloadly/AltStore) this restriction doesn't
//    apply since there is no review.
//  - Even with the audio trick, iOS can still kill the app under memory
//    pressure, and a full device reboot or force-quit (swipe up in the app
//    switcher) will stop it -- there is no way around that without a
//    jailbreak. The app relaunching the proxy in `App.swift` on foreground
//    is the mitigation: if it died, reopening the app brings it back.
//  - Sideloaded (unsigned, non-TestFlight/non-paid-account) apps built via
//    a free Apple ID re-sign every 7 days. Until then this keep-alive works
//    like any normal background-audio app.
//

import Foundation
import AVFoundation
import UIKit
import os.log

private let log = Logger(subsystem: "com.example.proxyapp", category: "keepalive")

final class BackgroundKeepAlive {

    static let shared = BackgroundKeepAlive()

    private var audioPlayer: AVAudioPlayer?
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    private var renewTimer: Timer?

    private init() {}

    func start() {
        configureAudioSession()
        playSilentLoop()
        beginBackgroundTask()
        observeLifecycle()
    }

    func stop() {
        audioPlayer?.stop()
        audioPlayer = nil
        endBackgroundTask()
        renewTimer?.invalidate()
        renewTimer = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: Audio session

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            // .playback (not .ambient) is what keeps running with the
            // screen locked and the ring/silent switch on silent.
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true, options: [])
        } catch {
            log.error("Failed to configure AVAudioSession: \(String(describing: error))")
        }
    }

    /// Plays a looping, effectively-silent (but not zero-amplitude, which
    /// some versions of iOS optimize away as "no audio" and suspend anyway)
    /// WAV file forever. The asset is generated at build time by
    /// `Resources/make_silence.sh` (see README) as `silence.wav`.
    private func playSilentLoop() {
        guard let url = Bundle.main.url(forResource: "silence", withExtension: "wav") else {
            log.error("silence.wav not found in bundle -- background keep-alive will be weaker (background-task only)")
            return
        }
        do {
            let player = try AVAudioPlayer(contentsOf: url)
            player.numberOfLoops = -1 // infinite
            player.volume = 0.01     // inaudible but technically non-zero output
            player.prepareToPlay()
            player.play()
            self.audioPlayer = player
        } catch {
            log.error("Failed to start silent audio loop: \(String(describing: error))")
        }
    }

    // MARK: Background task fallback

    private func beginBackgroundTask() {
        endBackgroundTask()
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "Socks5KeepAlive") { [weak self] in
            self?.endBackgroundTask()
        }
        // iOS only grants a finite background-task window (historically
        // ~30s, occasionally longer). Renewing it periodically doesn't
        // extend it indefinitely by itself, but combined with the audio
        // session being genuinely active, the process keeps running and
        // this just ensures we have a valid task handle if audio is ever
        // briefly interrupted (e.g. an incoming call).
        renewTimer?.invalidate()
        renewTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            self?.renewBackgroundTaskIfNeeded()
        }
    }

    private func renewBackgroundTaskIfNeeded() {
        if bgTask == .invalid {
            beginBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        if bgTask != .invalid {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
    }

    // MARK: Lifecycle

    private func observeLifecycle() {
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            guard let self = self,
                  let info = note.userInfo,
                  let typeValue = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeValue)
            else { return }
            switch type {
            case .began:
                log.info("Audio session interrupted (e.g. phone call) -- proxy may pause briefly")
            case .ended:
                self.configureAudioSession()
                self.playSilentLoop()
            @unknown default:
                break
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            // Make sure the proxy actually came back up if iOS killed the
            // process while backgrounded and the user is now relaunching.
            guard let self = self else { return }
            if Socks5Server.shared.stats.isRunning == false {
                Socks5Server.shared.start(port: Socks5Server.shared.stats.port)
            }
            self.beginBackgroundTask()
        }
    }
}
