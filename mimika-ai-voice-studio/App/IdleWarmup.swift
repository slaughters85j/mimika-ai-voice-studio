//
//  IdleWarmup.swift
//  mimika-ai-voice-studio
//
//  Keeps the Pocket-TTS models' GPU programs built while the app sits idle (MAVS-7). After a long idle macOS drops them, and the next synthesis waits about 11 s while they compile again. A tiny throwaway synthesis on a timer, and when the user or the Mac comes back, pays that cost before anyone asks for speech.
//
//  It must never make a sound. `run` throws every frame away, and this type holds nothing that can play audio. Never hand it a `StreamingPlayer`.
//

import AppKit
import Foundation
import os

// MARK: - IdleWarmup

@MainActor
final class IdleWarmup {

    /// How often the models run while idle. Held through a 10 hour idle with no slow run. If this is ever too long, the "Warmup" log shows SLOW runs.
    nonisolated static let defaultInterval: Duration = .seconds(600)
    /// Coming back to the app or waking the Mac warms up only if the last warm-up is older than this, so quick app switching does nothing.
    nonisolated static let defaultReturnGrace: Duration = .seconds(60)
    /// Enough audio frames to run all three models.
    private static let frames = 8

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.slaughters85j.pocket-tts-macos", category: "Warmup")

    private let engine: any TTSEngineProtocol
    private let interval: Duration
    private let returnGrace: Duration
    private let isBusy: @Sendable () -> Bool

    private var tasks: [Task<Void, Never>] = []
    private var activity: (any NSObjectProtocol)?
    private var lastRun = ContinuousClock.now
    private var isRunning = false

    // MARK: Init

    /// - Parameter isBusy: true while either voice engine is making speech. The warm-up then skips its turn, because Pocket-TTS is already warm or Fish needs the GPU.
    init(
        engine: any TTSEngineProtocol,
        interval: Duration = IdleWarmup.defaultInterval,
        returnGrace: Duration = IdleWarmup.defaultReturnGrace,
        isBusy: @escaping @Sendable () -> Bool = { SynthesisQuiescence.shared.hasActiveWork }
    ) {
        self.engine = engine
        self.interval = interval
        self.returnGrace = returnGrace
        self.isBusy = isBusy
    }

    isolated deinit { stop() }

    // MARK: Lifecycle

    /// Start the timer and listen for the user or the Mac coming back.
    func start() {
        guard tasks.isEmpty else { return }
        // Without this, App Nap can hold the timer back for as long as the app stays in the background.
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Keep the voice models ready"
        )
        let interval = interval
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                await self?.run(reason: "timer")
            }
        })
        listen(NotificationCenter.default, NSApplication.didBecomeActiveNotification, reason: "app opened")
        listen(NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification, reason: "Mac woke")
    }

    func stop() {
        tasks.forEach { $0.cancel() }
        tasks = []
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    private func listen(_ center: NotificationCenter, _ name: Notification.Name, reason: String) {
        tasks.append(Task { [weak self] in
            for await _ in center.notifications(named: name).map({ _ in () }) {
                await self?.runOnReturn(reason: reason)
            }
        })
    }

    // MARK: Running

    /// Warm up when someone comes back, unless a warm-up ran moments ago.
    func runOnReturn(reason: String) async {
        guard ContinuousClock.now - lastRun >= returnGrace else { return }
        await run(reason: reason)
    }

    /// Run the models once and throw the audio away.
    func run(reason: String) async {
        guard !isRunning, !isBusy(), let voice = engine.availableVoiceIDs().first else { return }
        isRunning = true
        defer { isRunning = false }

        var options = SynthesisOptions()
        options.maxFrames = Self.frames
        let started = ContinuousClock.now
        var produced = 0
        for await _ in engine.synthesize(text: "Ready.", voiceID: voice, options: options) { produced += 1 }
        let finished = ContinuousClock.now

        // The engine reports an error by ending the stream early, so no audio means the models did not run. Leaving `lastRun` alone lets the next return try again.
        guard produced > 0 else {
            Self.log.error("FAILED \(reason, privacy: .public), no audio was made")
            return
        }
        let line = "\(reason): took \(finished - started) after \(started - lastRun) without a warm-up"
        if finished - started > SlowSynthesis.limit {
            Self.log.error("SLOW \(line, privacy: .public)")
        } else {
            Self.log.notice("\(line, privacy: .public)")
        }
        lastRun = finished
    }
}
