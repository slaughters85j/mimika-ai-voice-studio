//
//  AppSettingsView+LocalLLM.swift
//  mimika-ai-voice-studio
//
//  The Local LLM Endpoint section. Base URL, model picker, load status, and the LM Studio download badge.

import AppKit
import SwiftUI

extension AppSettingsView {

    // MARK: - Local LLM section

    var lmStudioSection: some View {
        VStack(alignment: .leading, spacing: Theme.space3) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.space2) {
                Text("Local LLM Endpoint").font(Theme.fontSMBold).foregroundStyle(Theme.textPrimary)
                Spacer(minLength: 0)
                lmStudioDownloadBadge
            }
            Text("OpenAI-compatible HTTP API — works with LM Studio, Ollama, llama.cpp server, vLLM, LocalAI, etc. Used by the AI Writer in Single Voice and Multi-Talk, and by Chat for streaming replies.")
                .font(Theme.fontXS)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Text("Base URL").font(Theme.fontXS).foregroundStyle(Theme.textSecondary).frame(width: 90, alignment: .leading)
                TextField("http://localhost:1234", text: $workingBaseURL)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, Theme.space3)
                    .padding(.vertical, Theme.space2)
                    .themeInputField()
                    .accessibilityIdentifier("appSettings.baseURL")
            }

            HStack {
                Text("Model").font(Theme.fontXS).foregroundStyle(Theme.textSecondary).frame(width: 90, alignment: .leading)
                Picker("", selection: $workingCopy.model) {
                    Text("(none yet)").tag("")
                    ForEach(availableModels, id: \.self) { id in
                        Text(modelPickerLabel(for: id)).tag(id)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .disabled(modelLoadStatus.isBusy)
                .accessibilityIdentifier("appSettings.modelPicker")
                .frame(maxWidth: .infinity, alignment: .leading)

                Button(action: { Task { await loadModels() } }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 13))
                }
                .buttonStyle(.plain)
                .disabled(modelLoadStatus.isBusy)
                .help("Refresh downloaded catalog + loaded status")
                .accessibilityIdentifier("appSettings.refreshModels")
            }

            modelLoadStatusRow

            Toggle("Load this model automatically at launch", isOn: $workingCopy.autoLoadModelAtLaunch)
                .font(Theme.fontXS)
                .foregroundStyle(Theme.textSecondary)
                .accessibilityIdentifier("appSettings.autoLoadModel")

            Text(catalogStatusCaption)
                .font(.system(size: 10))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)

            if let modelLoadError {
                Text(modelLoadError)
                    .font(Theme.fontXS)
                    .foregroundStyle(Theme.errorFG)
            }

            HStack(spacing: Theme.space2) {
                Button(action: { Task { await testConnection() } }) {
                    Text("Test Connection")
                        .font(Theme.fontXS)
                        .foregroundStyle(Theme.accent)
                }
                .buttonStyle(.plain)
                .disabled(probeState == .probing)

                switch probeState {
                case .idle: EmptyView()
                case .probing:
                    ProgressView().controlSize(.mini)
                case let .ok(model):
                    Text("✓ \(model)")
                        .font(Theme.fontXS)
                        .foregroundStyle(Theme.successFG)
                case let .fail(reason):
                    Text("✗ \(reason)")
                        .font(Theme.fontXS)
                        .foregroundStyle(Theme.errorFG)
                }
            }
        }
    }

    var isSelectedModelLoaded: Bool {
        guard !workingCopy.model.isEmpty else { return false }
        return loadedModels.contains { idsRoughlyMatch($0, workingCopy.model) }
    }

    private var catalogStatusCaption: String {
        let catalog = availableModels.count
        let loaded = loadedModels.count
        if catalog == 0 && loaded == 0 { return "" }
        return "\(catalog) downloaded · \(loaded) loaded"
    }

    /// Live load progress under the picker — only shows success after re-query.
    @ViewBuilder
    private var modelLoadStatusRow: some View {
        switch modelLoadStatus {
        case .idle:
            // The picker auto-loads on a change, so a pick that is already correct but not running has no way to be started — this is that control. Idle with nothing picked stays silent.
            if !workingCopy.model.isEmpty, !isSelectedModelLoaded {
                HStack(spacing: Theme.space2) {
                    Image(systemName: "circle.dashed")
                        .foregroundStyle(Theme.textSecondary)
                        .font(.system(size: 12))
                    Text("Not loaded — \(shortModelName(workingCopy.model))")
                        .font(Theme.fontXS)
                        .foregroundStyle(Theme.textSecondary)
                    Button("Load") {
                        Task { await loadSelectedModel(userPicked: workingCopy.model) }
                    }
                    .buttonStyle(.plain)
                    .font(Theme.fontXS)
                    .foregroundStyle(Theme.accent)
                }
                .accessibilityIdentifier("appSettings.modelNotLoaded")
            } else {
                EmptyView()
            }
        case let .loading(id):
            HStack(spacing: Theme.space2) {
                ProgressView().controlSize(.mini)
                Text("Loading \(shortModelName(id))…")
                    .font(Theme.fontXS)
                    .foregroundStyle(Theme.warningFG)
                Text("This can take a minute for large models.")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.textSecondary)
            }
            .accessibilityIdentifier("appSettings.modelLoading")
        case let .verifying(id):
            HStack(spacing: Theme.space2) {
                ProgressView().controlSize(.mini)
                Text("Verifying \(shortModelName(id)) is ready…")
                    .font(Theme.fontXS)
                    .foregroundStyle(Theme.warningFG)
            }
            .accessibilityIdentifier("appSettings.modelVerifying")
        case let .loaded(id):
            HStack(spacing: Theme.space2) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Theme.successFG)
                    .font(.system(size: 12))
                Text("Loaded — \(shortModelName(id))")
                    .font(Theme.fontXS)
                    .foregroundStyle(Theme.successFG)
                Button("Eject") {
                    Task { await ejectSelectedModel() }
                }
                .buttonStyle(.plain)
                .font(Theme.fontXS)
                .foregroundStyle(Theme.accent)
                .help("Unload this model and free its memory on the server")
            }
            .accessibilityIdentifier("appSettings.modelLoaded")
        case let .failed(id, reason):
            HStack(spacing: Theme.space2) {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(Theme.errorFG)
                    .font(.system(size: 12))
                Text("Failed to load \(shortModelName(id)) — \(reason)")
                    .font(Theme.fontXS)
                    .foregroundStyle(Theme.errorFG)
                    .lineLimit(2)
                Button("Retry") {
                    Task { await loadSelectedModel(userPicked: id) }
                }
                .buttonStyle(.plain)
                .font(Theme.fontXS)
                .foregroundStyle(Theme.accent)
                .disabled(modelLoadStatus.isBusy)
            }
            .accessibilityIdentifier("appSettings.modelLoadFailed")
        }
    }

    private func modelPickerLabel(for id: String) -> String {
        loadedModels.contains(where: { idsRoughlyMatch($0, id) }) ? "● \(id)" : id
    }

    private func shortModelName(_ id: String) -> String {
        id.split(separator: "/").last.map(String.init) ?? id
    }

    func idsRoughlyMatch(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        if a.hasSuffix(b) || b.hasSuffix(a) { return true }
        let ta = a.split(separator: "/").last.map(String.init) ?? a
        let tb = b.split(separator: "/").last.map(String.init) ?? b
        return ta == tb
    }

    /// Badge that deep-links to LM Studio’s macOS arm64 download when the app isn’t installed; grayed out when `LM Studio.app` is already on disk.
    private var lmStudioDownloadBadge: some View {
        let installed = LMStudioInstall.isInstalled
        return Button {
            guard !installed else { return }
            NSWorkspace.shared.open(LMStudioInstall.downloadURL)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: installed ? "checkmark.circle.fill" : "arrow.down.circle")
                    .font(.system(size: 11, weight: .semibold))
                Text(installed ? "LM Studio installed" : "Get LM Studio")
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(installed ? Theme.textSecondary : Theme.badgeSingleFG)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule()
                    .fill(installed ? Theme.bgTertiary.opacity(0.6) : Theme.badgeSingleBG)
            )
        }
        .buttonStyle(.plain)
        .disabled(installed)
        .opacity(installed ? 0.7 : 1)
        .help(installed
              ? "LM Studio is installed on this Mac"
              : "Download LM Studio — free local LLM app (macOS Apple Silicon)")
        .accessibilityIdentifier("appSettings.lmStudioDownload")
    }
}

// MARK: - LM Studio install detection

/// Detects a local LM Studio.app and provides the official macOS arm64 download.
enum LMStudioInstall {
    /// Official latest macOS Apple Silicon build (redirects to current version).
    static let downloadURL = URL(string: "https://lmstudio.ai/download/latest/darwin/arm64")!

    /// True when LM Studio.app is present in common install locations.
    static var isInstalled: Bool {
        let candidates = [
            "/Applications/LM Studio.app",
            "/Applications/AI/LM Studio.app",
            NSHomeDirectory() + "/Applications/LM Studio.app",
        ]
        return candidates.contains { FileManager.default.fileExists(atPath: $0) }
    }
}
