import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @State private var metadata: MP3FileMetadata?
    @State private var analysisResult: MP3AnalysisResult?
    @State private var isLoadingMetadata = false
    @State private var isAnalyzingDSP = false
    @State private var errorMessage: String?
    @State private var isFileImporterPresented = false
    @State private var isTargetedForDrop = false
    @State private var selectedDemoPreset = 0
    @State private var analysisTask: Task<Void, Never>?

    private let demoPresets: [(label: String, bpm: Double, rootPitchClass: Int, isMinor: Bool)] = [
        ("A Minor • 124 BPM (House)", 124.0, 9, true),
        ("F♯ Minor • 128 BPM (Techno)", 128.0, 6, true),
        ("C Major • 110 BPM (Groove)", 110.0, 0, false),
        ("E♭ Minor • 140 BPM (Electronic)", 140.0, 3, true)
    ]

    var body: some View {
        VStack(spacing: 0) {
            topToolbar

            ZStack {
                MP3PreviewView(
                    metadata: metadata,
                    analysisResult: analysisResult,
                    isLoadingMetadata: isLoadingMetadata,
                    isAnalyzingDSP: isAnalyzingDSP,
                    errorMessage: errorMessage,
                    autoPlayOnPreview: false,
                    onAnalyzeRequested: {
                        if let meta = metadata {
                            startBackgroundAnalysis(for: meta)
                        }
                    }
                )

                if isTargetedForDrop {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.45), style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                        .background(Color.black.opacity(0.65))
                        .padding(12)
                        .overlay {
                            VStack(spacing: 6) {
                                Image(systemName: "arrow.down.doc")
                                    .font(.system(size: 24, weight: .light))
                                    .foregroundStyle(.white)
                                Text("Drop MP3 File")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(.white)
                            }
                        }
                }
            }
            .dropDestination(for: URL.self) { urls, _ in
                guard let firstURL = urls.first else { return false }
                loadFileMetadata(url: firstURL)
                return true
            } isTargeted: { targeted in
                isTargetedForDrop = targeted
            }
        }
        .frame(width: 520, height: 326)
        .preferredColorScheme(.dark)
        .fileImporter(
            isPresented: $isFileImporterPresented,
            allowedContentTypes: [.mp3, .audio],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let url = urls.first {
                    loadFileMetadata(url: url)
                }
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
        .task {
            if metadata == nil && !isLoadingMetadata {
                loadDemoPreset(index: 0)
            }
        }
    }

    private var topToolbar: some View {
        HStack(spacing: 8) {
            Text("big freesteils baba mp3 analyzer")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color(white: 0.88))

            Spacer()

            Menu {
                ForEach(demoPresets.indices, id: \.self) { idx in
                    Button(demoPresets[idx].label) {
                        selectedDemoPreset = idx
                        loadDemoPreset(index: idx)
                    }
                }
            } label: {
                Label("Demo", systemImage: "music.note.list")
                    .font(.system(size: 11))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()

            Button {
                isFileImporterPresented = true
            } label: {
                Label("Open MP3…", systemImage: "folder")
                    .font(.system(size: 11))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color(red: 0.11, green: 0.11, blue: 0.12))
    }

    private func loadFileMetadata(url: URL) {
        analysisTask?.cancel()
        isLoadingMetadata = true
        isAnalyzingDSP = false
        errorMessage = nil
        analysisResult = nil

        Task {
            do {
                let meta = try await Task.detached(priority: .userInitiated) {
                    try await MP3AudioAnalyzer.loadMetadata(url: url)
                }.value
                await MainActor.run {
                    self.metadata = meta
                    self.isLoadingMetadata = false
                    self.startBackgroundAnalysis(for: meta)
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.isLoadingMetadata = false
                }
            }
        }
    }

    private func startBackgroundAnalysis(for meta: MP3FileMetadata) {
        analysisTask?.cancel()
        isAnalyzingDSP = true

        analysisTask = Task {
            do {
                let result = try await Task.detached(priority: .utility) {
                    try await MP3AudioAnalyzer.analyze(url: meta.fileURL, existingMetadata: meta)
                }.value
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard self.metadata?.fileURL == meta.fileURL else { return }
                    self.analysisResult = result
                    self.isAnalyzingDSP = false
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard self.metadata?.fileURL == meta.fileURL else { return }
                    self.isAnalyzingDSP = false
                }
            }
        }
    }

    private func loadDemoPreset(index: Int) {
        let preset = demoPresets[index]
        analysisTask?.cancel()
        isLoadingMetadata = true
        isAnalyzingDSP = false
        errorMessage = nil
        analysisResult = nil

        Task {
            do {
                let demoURL = try await Task.detached(priority: .userInitiated) {
                    try MP3AudioAnalyzer.generateDemoAudioFile(
                        bpm: preset.bpm,
                        rootPitchClass: preset.rootPitchClass,
                        isMinor: preset.isMinor,
                        label: preset.label
                    )
                }.value
                let meta = try await Task.detached(priority: .userInitiated) {
                    try await MP3AudioAnalyzer.loadMetadata(url: demoURL)
                }.value
                await MainActor.run {
                    self.metadata = meta
                    self.isLoadingMetadata = false
                    self.startBackgroundAnalysis(for: meta)
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.isLoadingMetadata = false
                }
            }
        }
    }
}

#Preview {
    ContentView()
}
