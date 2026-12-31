//
//  EnsembleSurfaceView.swift
//  mimika-ai-voice-studio
//
//  The Ensemble sub-mode surface hosted inside the Chat tab. Renders the shared transcript (one row per turn, tinted per speaker), the run controls (Start / Step / Pause / Resume / Stop), and a composer so the user can jump in as a peer. The connection pill + cast/export/view controls live in ChatView's single top bar (mirroring Solo) — this view owns only the body.
//

import SwiftUI

struct EnsembleSurfaceView: View {
    @Bindable var viewModel: EnsembleViewModel
    let player: StreamingPlayer
    let viewMode: ViewMode

    /// Transient control-bar confirmation (grenade armed, pausing, …) + the grenade info popover.
    @State private var controlFlash: ControlFlash?
    @State private var controlFlashToken = 0
    @State private var showGrenadeInfo = false
    /// Drives the attention shake on the grenade flame (armed or collapse nudge).
    @State private var grenadeShakeTick = false
    @State var dropIsTargeted = false
    /// Driven by MacTextEditor's laid-out content height (see the composer).
    @State var composerHeight: CGFloat = 42
    /// Turn being edited from the hover actions.
    @State var editingTurn: EnsembleTurn?

    /// A short, self-dismissing message shown centered in the controls bar.
    private struct ControlFlash {
        let text: String
        let systemImage: String
        let tint: Color
    }

    var body: some View {
        VStack(spacing: 0) {
            if let notice = viewModel.castLoadedNotice {
                reuseNotice(notice)
                Divider().background(Theme.borderColor)
            }
            if viewMode == .orb {
                OrbView(amplitudeSource: player.currentAmplitude)
                    .background(Color.black)
            } else {
                transcript
            }
            Divider().background(Theme.borderColor)
            controls
            composer
        }
        .onAppear {
            viewModel.startHealthChecks()
            viewModel.autoLoadLastCastIfFresh()
        }
        .onDisappear { viewModel.stopHealthChecks() }
        .onChange(of: viewModel.pendingGrenade) { _, armed in
            if armed { triggerGrenadeShake(pulses: 4) }
        }
        .onChange(of: viewModel.agreementCollapsed) { _, collapsed in
            if collapsed, !viewModel.pendingGrenade { triggerGrenadeShake(pulses: 2) }
        }
        .sheet(item: $viewModel.previewAttachment) { attachment in
            ChatImagePreviewView(
                attachment: attachment,
                close: { viewModel.previewAttachment = nil }
            )
        }
        .sheet(item: $editingTurn) { turn in
            ChatMessageEditorSheet(
                content: turn.content,
                allowsEmpty: !turn.attachments.isEmpty,
                onCancel: { editingTurn = nil },
                onSave: { content in
                    viewModel.updateTurnContent(id: turn.id, content: content)
                    editingTurn = nil
                }
            )
        }
    }

    // MARK: - Grenade and flash messages

    /// Always-available disruption: arms a one-shot "break the consensus" on the next turn. Larger + shakes when collapse is detected or already armed so it's hard to miss; stays lit while `pendingGrenade` waits for a speaker.
    private var grenadeButton: some View {
        let nudge = viewModel.agreementCollapsed
        let armed = viewModel.pendingGrenade
        let hot = nudge || armed
        return Button(action: armGrenade) {
            HStack(spacing: 4) {
                Image(systemName: "flame.fill")
                    .font(.system(size: armed || nudge ? 18 : 16, weight: .semibold))
                    .symbolEffect(.bounce, value: grenadeShakeTick)
                if armed {
                    Text("ARMED")
                        .font(.system(size: 9, weight: .bold))
                }
            }
            .foregroundStyle(hot ? .white : Theme.textSecondary)
            .padding(.horizontal, Theme.space2)
            .padding(.vertical, Theme.space1)
            .background(hot ? Theme.warningFG : Theme.warningFG.opacity(0.18))
            .clipShape(Capsule())
            .scaleEffect(grenadeShakeTick ? 1.12 : 1.0)
            .rotationEffect(.degrees(grenadeShakeTick ? -8 : 0))
            .animation(
                .spring(response: 0.18, dampingFraction: 0.35),
                value: grenadeShakeTick
            )
        }
        .buttonStyle(.plain)
        .disabled(armed) // already waiting for next speaker
        .opacity(armed ? 0.95 : 1)
        .help(armed
              ? "Grenade armed — the next cast member will detonate the consensus"
              : (nudge
                 ? "The cast is nodding along — throw a grenade to detonate the consensus"
                 : "Throw a grenade — force the next speaker to drop a bombshell"))
        .accessibilityIdentifier("ensemble.grenade")
        .accessibilityValue(armed ? "Armed" : (nudge ? "Suggested" : "Ready"))
    }

    /// Pulse the flame so arming / collapse is noticeable.
    private func triggerGrenadeShake(pulses: Int) {
        Task { @MainActor in
            for _ in 0..<pulses {
                withAnimation(.spring(response: 0.16, dampingFraction: 0.32)) {
                    grenadeShakeTick = true
                }
                try? await Task.sleep(for: .milliseconds(140))
                withAnimation(.spring(response: 0.22, dampingFraction: 0.55)) {
                    grenadeShakeTick = false
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    /// Yellow info affordance next to the grenade — a tappable explainer so the flame's purpose is discoverable.
    private var grenadeInfoButton: some View {
        Button(action: { showGrenadeInfo = true }) {
            Image(systemName: "info.circle")
                .font(.system(size: 12))
                .foregroundStyle(Theme.warningFG)
        }
        .buttonStyle(.plain)
        .help("What does the grenade do?")
        .popover(isPresented: $showGrenadeInfo, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: Theme.space2) {
                Label("Throw a grenade", systemImage: "flame.fill")
                    .font(Theme.fontSMBold).foregroundStyle(Theme.warningFG)
                Text("Arms a one-shot bombshell: the next speaker is ordered to detonate the consensus with a secret, accusation, or hard pivot — not a polite quibble. The flame lights up on its own when the cast starts agreeing too much — but you can throw it any time.")
                    .font(Theme.fontXS).foregroundStyle(Theme.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Theme.space3)
            .frame(width: 260)
        }
        .accessibilityIdentifier("ensemble.grenadeInfo")
    }

    /// Transient, self-dismissing confirmation rendered centered in the controls.
    private func flashLabel(_ f: ControlFlash) -> some View {
        HStack(spacing: Theme.space1) {
            Image(systemName: f.systemImage).font(.system(size: 11))
            Text(f.text).font(Theme.fontXS)
        }
        .foregroundStyle(f.tint)
        .transition(.opacity.combined(with: .scale(scale: 0.96)))
    }

    /// Arm the grenade + multi-channel confirmation (flash + shake + toast).
    private func armGrenade() {
        guard !viewModel.pendingGrenade else { return }
        viewModel.throwGrenade()
        triggerGrenadeShake(pulses: 5)
        flash(ControlFlash(text: "Grenade armed — next speaker drops a bombshell",
                           systemImage: "flame.fill", tint: Theme.warningFG),
              seconds: 4.0)
    }

    /// Pause + flash. pause() defers to the END of the current turn (it just flips advanceMode to .step), so the message says so rather than "Paused".
    private func pauseTapped() {
        viewModel.pause()
        flash(ControlFlash(text: "Pausing after this line…",
                           systemImage: "pause.fill", tint: Theme.textSecondary))
    }

    /// Show a transient control-bar message that auto-dismisses (token-guarded so a newer flash isn't cleared early by an older one's timer).
    private func flash(_ f: ControlFlash, seconds: Double = 2.5) {
        controlFlashToken += 1
        let token = controlFlashToken
        withAnimation(.easeOut(duration: 0.2)) { controlFlash = f }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            if token == controlFlashToken {
                withAnimation(.easeIn(duration: 0.4)) { controlFlash = nil }
            }
        }
    }

    /// Transient "last cast loaded" / "saved" confirmation banner.
    private func reuseNotice(_ text: String) -> some View {
        HStack(spacing: Theme.space2) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.successFG)
            Text(text).font(Theme.fontXS).foregroundStyle(Theme.textPrimary)
            Spacer()
        }
        .padding(.horizontal, Theme.space6)
        .padding(.vertical, Theme.space2)
        .background(Theme.bgSecondary)
    }

    // MARK: - Controls

    @ViewBuilder
    private var controls: some View {
        HStack(spacing: Theme.space3) {
            switch viewModel.runState {
            case .idle, .error:
                controlButton("Start", "play.fill") { viewModel.start() }
                controlButton("Step", "forward.frame.fill") { viewModel.stepOnce() }
            case .awaitingStep:
                controlButton("Resume", "play.fill") { viewModel.resume() }
                controlButton("Step", "forward.frame.fill") { viewModel.stepOnce() }
                controlButton("Stop", "stop.fill") { viewModel.stop() }
            default:
                controlButton("Pause", "pause.fill") { pauseTapped() }
                controlButton("Stop", "stop.fill") { viewModel.stop() }
            }
            Spacer()
            if let f = controlFlash {
                flashLabel(f)
                Spacer()
            }
            if !viewModel.cast.isEmpty {
                grenadeInfoButton
                grenadeButton
            }
        }
        .padding(.horizontal, Theme.space6)
        .padding(.vertical, Theme.space2)
        .background(Theme.bgPrimary)
    }

    private func controlButton(_ title: String, _ icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(Theme.fontSM)
                .foregroundStyle(Theme.textPrimary)
                .padding(.horizontal, Theme.space3)
                .padding(.vertical, Theme.space2)
                .background(Theme.bgTertiary)
                .clipShape(RoundedRectangle(cornerRadius: Theme.radius))
        }
        .buttonStyle(.plain)
    }
}
