import SwiftUI
import AVFoundation
import Observation
#if os(macOS)
import AppKit
#endif

@MainActor
@Observable
final class MP3AudioPreviewPlayer {
    var isPlaying: Bool = false
    var currentTime: TimeInterval = 0
    var duration: TimeInterval = 0
    var volume: Double = 1.0 {
        didSet {
            player?.volume = Float(max(0.0, min(1.0, volume)))
        }
    }
    var playbackRate: Double = 1.0 {
        didSet {
            player?.rate = Float(max(0.5, min(2.0, playbackRate)))
        }
    }

    static let availableRates: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    private var player: AVAudioPlayer?
    private var progressTask: Task<Void, Never>?
    private var configuredURL: URL?
    private var autoPlayedURL: URL?

    func configure(with url: URL, shouldAutoPlay: Bool = false) {
        if configuredURL == url, let existingPlayer = player {
            if shouldAutoPlay && autoPlayedURL != url && !existingPlayer.isPlaying {
                autoPlayedURL = url
                existingPlayer.rate = Float(playbackRate)
                existingPlayer.play()
                isPlaying = true
                startProgressTask()
            }
            return
        }
        stop()
        configuredURL = url
        let hasScope = url.startAccessingSecurityScopedResource()
        defer {
            if hasScope {
                url.stopAccessingSecurityScopedResource()
            }
        }
        do {
            let audioPlayer = try AVAudioPlayer(contentsOf: url)
            audioPlayer.enableRate = true
            audioPlayer.rate = Float(playbackRate)
            audioPlayer.volume = Float(volume)
            audioPlayer.prepareToPlay()
            self.player = audioPlayer
            self.duration = audioPlayer.duration
            self.currentTime = 0
            if shouldAutoPlay {
                self.autoPlayedURL = url
                audioPlayer.play()
                self.isPlaying = true
                startProgressTask()
            }
        } catch {
            self.player = nil
        }
    }

    func togglePlayback() {
        guard let player else { return }
        if player.isPlaying {
            player.pause()
            isPlaying = false
            stopProgressTask()
        } else {
            player.rate = Float(playbackRate)
            player.play()
            isPlaying = true
            startProgressTask()
        }
    }

    func skip(by deltaSeconds: Double) {
        guard let player, player.duration > 0 else { return }
        let target = max(0, min(player.duration, player.currentTime + deltaSeconds))
        player.currentTime = target
        currentTime = target
    }

    func seek(to fraction: Double) {
        guard let player, player.duration > 0 else { return }
        let target = max(0, min(player.duration, fraction * player.duration))
        player.currentTime = target
        currentTime = target
    }

    func stop() {
        player?.stop()
        isPlaying = false
        stopProgressTask()
    }

    private func startProgressTask() {
        stopProgressTask()
        progressTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let player = self.player else { break }
                self.currentTime = player.currentTime
                if !player.isPlaying {
                    self.isPlaying = false
                    break
                }
                try? await Task.sleep(for: .milliseconds(60))
            }
        }
    }

    private func stopProgressTask() {
        progressTask?.cancel()
        progressTask = nil
    }
}

// MARK: - Liquid Glass View Modifiers

private extension View {
    @ViewBuilder
    func liquidGlassCapsule(interactive: Bool = false) -> some View {
        if #available(macOS 26.0, iOS 26.0, *) {
            self.glassEffect(interactive ? .regular.interactive() : .regular, in: Capsule())
        } else {
            self
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(0.32),
                                    Color.white.opacity(0.10)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.8
                        )
                )
        }
    }

    @ViewBuilder
    func liquidGlassCircle(interactive: Bool = true) -> some View {
        if #available(macOS 26.0, iOS 26.0, *) {
            self.glassEffect(interactive ? .regular.interactive() : .regular, in: Circle())
        } else {
            self
                .background(.ultraThinMaterial, in: Circle())
                .overlay(
                    Circle()
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(0.45),
                                    Color.white.opacity(0.15)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 1.0
                        )
                )
        }
    }
}

struct MP3PreviewView: View {
    let metadata: MP3FileMetadata?
    let analysisResult: MP3AnalysisResult?
    let isLoadingMetadata: Bool
    let isAnalyzingDSP: Bool
    let errorMessage: String?
    var autoPlayOnPreview: Bool = true
    var onAnalyzeRequested: (() -> Void)?

    @State private var audioPlayer = MP3AudioPreviewPlayer()
    @State private var didCopy: Bool = false

    private var activeMetadata: MP3FileMetadata? {
        analysisResult?.metadata ?? metadata
    }

    /// True when opened in the full-size Spacebar Quick Look window (520x290),
    /// and false when embedded inside Finder's column/list preview pane.
    private func isSpacebarQuickLookWindow(size: CGSize) -> Bool {
        size.width >= 485 && size.height >= 265
    }

    var body: some View {
        GeometryReader { geo in
            let isSpacebarWindow = isSpacebarQuickLookWindow(size: geo.size)
            ZStack {
                // Semi-transparent background so Apple's native Quick Look / Finder vibrancy shines through
                if isSpacebarWindow {
                    Rectangle()
                        .fill(.ultraThinMaterial)
                        .opacity(0.45)
                        .ignoresSafeArea()
                } else {
                    Color.clear
                        .ignoresSafeArea()
                }

                if isLoadingMetadata {
                    loadingStateView
                } else if let errorMessage {
                    errorStateView(errorMessage)
                } else if let meta = activeMetadata {
                    Group {
                        if isSpacebarWindow {
                            spacebarQuickLookLayout(for: meta, size: geo.size)
                        } else {
                            finderColumnCoverOnlyLayout(for: meta, size: geo.size)
                        }
                    }
                    .onAppear {
                        audioPlayer.configure(
                            with: meta.fileURL,
                            shouldAutoPlay: autoPlayOnPreview && isSpacebarWindow
                        )
                    }
                    .onChange(of: meta.fileURL) { _, newURL in
                        audioPlayer.configure(
                            with: newURL,
                            shouldAutoPlay: autoPlayOnPreview && isSpacebarWindow
                        )
                    }
                    .onChange(of: isSpacebarWindow) { _, nowInSpacebarWindow in
                        if nowInSpacebarWindow && autoPlayOnPreview {
                            audioPlayer.configure(with: meta.fileURL, shouldAutoPlay: true)
                        }
                    }
                    .onDisappear {
                        audioPlayer.stop()
                    }
                } else {
                    emptyStateView
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .preferredColorScheme(.dark)
    }

    // MARK: - States

    private var loadingStateView: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.regular)
            Text("Loading Audio…")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
    }

    private func errorStateView(_ message: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.secondary)
            Text("Unable to Preview Audio")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
            Text(message)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 20)
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 8) {
            Image(systemName: "music.note")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.secondary)
            Text("No Audio File Selected")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - 1. Finder Column Preview: Minimal Album Cover + Liquid Glass Play Button

    private func finderColumnCoverOnlyLayout(for meta: MP3FileMetadata, size: CGSize) -> some View {
        let coverSize = max(80, min(230, min(size.width - 20, size.height - 8)))
        let totalSecs = audioPlayer.duration > 0 ? audioPlayer.duration : meta.durationSeconds
        let progress = totalSecs > 0 ? min(1.0, max(0.0, audioPlayer.currentTime / totalSecs)) : 0

        return ZStack {
            artworkSquare(for: meta, size: coverSize)
                .shadow(color: .black.opacity(0.28), radius: 10, y: 4)

            Button {
                audioPlayer.togglePlayback()
            } label: {
                ZStack {
                    if audioPlayer.isPlaying && progress > 0 {
                        Circle()
                            .trim(from: 0, to: progress)
                            .stroke(Color.white.opacity(0.85), style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .frame(width: 42, height: 42)
                    }

                    Image(systemName: audioPlayer.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .offset(x: audioPlayer.isPlaying ? 0 : 1.5)
                        .frame(width: 44, height: 44)
                        .liquidGlassCircle(interactive: true)
                }
            }
            .buttonStyle(.plain)
            .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 2. Spacebar Quick Look Full Layout with Liquid Glass

    private func spacebarQuickLookLayout(for meta: MP3FileMetadata, size: CGSize) -> some View {
        let w = max(240, size.width)
        let h = max(160, size.height)

        let transportHeight: CGFloat = 40
        let bottomPad: CGFloat = 12
        let topPad: CGFloat = 14
        let sidePad: CGFloat = max(18, min(36, w * 0.06))
        let columnGap: CGFloat = max(18, min(28, w * 0.05))

        let availableUpperHeight = max(90, h - transportHeight - bottomPad - topPad - 14)
        let artSize = max(90, min(164, min(w * 0.34, availableUpperHeight)))

        return VStack(spacing: 0) {
            HStack(alignment: .center, spacing: columnGap) {
                artworkSquare(for: meta, size: artSize)
                    .shadow(color: .black.opacity(0.28), radius: 10, y: 4)

                VStack(alignment: .trailing, spacing: 0) {
                    volumePill(containerWidth: w)

                    Spacer(minLength: 4)

                    rightMetadataAndAnalysisArea(for: meta)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Spacer(minLength: 4)
                }
                .frame(maxWidth: .infinity, maxHeight: availableUpperHeight)
            }
            .padding(.leading, sidePad)
            .padding(.trailing, max(14, sidePad * 0.55))
            .padding(.top, topPad)

            Spacer(minLength: 6)

            bottomFloatingTransportPill(for: meta, height: transportHeight)
                .padding(.horizontal, 14)
                .padding(.bottom, bottomPad)
        }
    }

    // MARK: - Left Square Cover Art / White Note Placeholder

    @ViewBuilder
    private func artworkSquare(for meta: MP3FileMetadata, size: CGFloat) -> some View {
        #if os(macOS)
        if let data = meta.artworkData, let nsImage = NSImage(data: data) {
            Image(nsImage: nsImage)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: size, height: size)
                .clipped()
        } else {
            defaultNoteSquare(size: size)
        }
        #else
        defaultNoteSquare(size: size)
        #endif
    }

    private func defaultNoteSquare(size: CGFloat) -> some View {
        ZStack {
            Rectangle()
                .fill(Color(white: 0.96))
            Image(systemName: "music.note")
                .font(.system(size: size * 0.52, weight: .regular))
                .foregroundStyle(Color(white: 0.78))
        }
        .frame(width: size, height: size)
    }

    // MARK: - Top-Right Liquid Glass Volume Pill

    private func volumePill(containerWidth: CGFloat) -> some View {
        let sliderWidth = max(72, min(110, containerWidth * 0.21))
        let pillHeight: CGFloat = 34
        let knobSize: CGFloat = 15

        return HStack(spacing: 9) {
            GeometryReader { geo in
                let progress = min(1.0, max(0.0, audioPlayer.volume))
                let trackWidth = max(1, geo.size.width - knobSize)

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.22))
                        .frame(height: 4)

                    Capsule()
                        .fill(Color.white)
                        .frame(width: knobSize * 0.5 + trackWidth * progress, height: 4)

                    Circle()
                        .fill(Color.white)
                        .frame(width: knobSize, height: knobSize)
                        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                        .offset(x: trackWidth * progress)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let frac = (value.location.x - knobSize * 0.5) / trackWidth
                            audioPlayer.volume = min(1.0, max(0.0, Double(frac)))
                        }
                )
            }
            .frame(width: sliderWidth, height: knobSize + 2)

            Image(systemName: audioPlayer.volume < 0.02 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.88))
        }
        .padding(.horizontal, 15)
        .frame(height: pillHeight)
        .liquidGlassCapsule(interactive: true)
    }

    // MARK: - Right Metadata & Liquid Glass Analyze Button

    private func rightMetadataAndAnalysisArea(for meta: MP3FileMetadata) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if meta.artist != "Unknown Artist" && !meta.artist.isEmpty {
                Text(meta.artist)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .lineLimit(1)
            }
            if meta.album != "Unknown Album" && !meta.album.isEmpty {
                Text(meta.album)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.62))
                    .lineLimit(1)
            }

            HStack(spacing: 4) {
                Text("Time:")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.60))
                Text(meta.durationFormatted)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.82))
                    .monospacedDigit()
            }

            if let result = analysisResult {
                ViewThatFits(in: .horizontal) {
                    analyzedKeyBPMRow(for: result)
                    analyzedKeyBPMStacked(for: result)
                }
                .padding(.top, 2)
            } else {
                Button {
                    onAnalyzeRequested?()
                } label: {
                    HStack(spacing: 6) {
                        if isAnalyzingDSP {
                            ProgressView()
                                .controlSize(.small)
                            Text("Analyzing…")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Color.white.opacity(0.88))
                        } else {
                            Image(systemName: "waveform")
                                .font(.system(size: 11, weight: .medium))
                            Text("Analyze Key & BPM")
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                        }
                    }
                    .foregroundStyle(Color.white.opacity(0.92))
                    .padding(.horizontal, 14)
                    .frame(height: 30)
                    .liquidGlassCapsule(interactive: true)
                }
                .buttonStyle(.plain)
                .disabled(isAnalyzingDSP)
                .padding(.top, 3)
            }
        }
    }

    private func analyzedKeyBPMRow(for result: MP3AnalysisResult) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 3) {
                Text("BPM:")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.60))
                Text(result.bpmFormatted)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .monospacedDigit()
            }

            HStack(spacing: 3) {
                Text("Key:")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.60))
                Text("\(result.shortKey) (\(result.camelotCode))")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .lineLimit(1)
            }

            copySmallButton(for: result)
        }
        .fixedSize(horizontal: true, vertical: false)
    }

    private func analyzedKeyBPMStacked(for result: MP3AnalysisResult) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 3) {
                Text("BPM:")
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.60))
                Text(result.bpmFormatted)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .monospacedDigit()
            }

            HStack(spacing: 6) {
                HStack(spacing: 3) {
                    Text("Key:")
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(Color.white.opacity(0.60))
                    Text("\(result.shortKey) (\(result.camelotCode))")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Color.white.opacity(0.92))
                        .lineLimit(1)
                }
                copySmallButton(for: result)
            }
        }
    }

    private func copySmallButton(for result: MP3AnalysisResult) -> some View {
        Button {
            let summary = "\(result.bpmRounded) BPM • \(result.camelotCode) (\(result.musicalKey))"
            #if os(macOS)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(summary, forType: .string)
            #endif
            didCopy = true
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.4))
                didCopy = false
            }
        } label: {
            Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.78))
        }
        .buttonStyle(.plain)
        .help("Copy Key & BPM")
    }

    // MARK: - Bottom Floating Liquid Glass Transport Pill Bar

    private func bottomFloatingTransportPill(for meta: MP3FileMetadata, height: CGFloat) -> some View {
        let totalSecs = audioPlayer.duration > 0 ? audioPlayer.duration : meta.durationSeconds
        let iconSize: CGFloat = 15
        let knobSize: CGFloat = 15

        return HStack(spacing: 11) {
            Button {
                audioPlayer.skip(by: -15)
            } label: {
                Image(systemName: "gobackward.15")
                    .font(.system(size: iconSize, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.85))
            }
            .buttonStyle(.plain)

            Button {
                audioPlayer.togglePlayback()
            } label: {
                Image(systemName: audioPlayer.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: iconSize, weight: .semibold))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .frame(width: 18)
            }
            .buttonStyle(.plain)

            Button {
                audioPlayer.skip(by: 15)
            } label: {
                Image(systemName: "goforward.15")
                    .font(.system(size: iconSize, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.85))
            }
            .buttonStyle(.plain)

            Text(formatZeroPaddedTime(audioPlayer.currentTime))
                .font(.system(size: 12, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(Color.white.opacity(0.62))
                .frame(width: 37, alignment: .trailing)

            GeometryReader { geo in
                let progress = totalSecs > 0 ? min(1.0, max(0.0, audioPlayer.currentTime / totalSecs)) : 0
                let trackWidth = max(1, geo.size.width - knobSize)

                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.20))
                        .frame(height: 4.5)

                    Capsule()
                        .fill(Color.white.opacity(0.88))
                        .frame(width: knobSize * 0.5 + trackWidth * progress, height: 4.5)

                    Circle()
                        .fill(Color.white)
                        .frame(width: knobSize, height: knobSize)
                        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
                        .offset(x: trackWidth * progress)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let frac = (value.location.x - knobSize * 0.5) / trackWidth
                            audioPlayer.seek(to: min(1.0, max(0.0, Double(frac))))
                        }
                )
            }
            .frame(height: knobSize + 2)

            Text(formatZeroPaddedTime(totalSecs))
                .font(.system(size: 12, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(Color.white.opacity(0.62))
                .frame(width: 37, alignment: .leading)

            Menu {
                ForEach(MP3AudioPreviewPlayer.availableRates, id: \.self) { rate in
                    Button {
                        audioPlayer.playbackRate = rate
                    } label: {
                        HStack {
                            Text(formatRateLabel(rate))
                            if abs(audioPlayer.playbackRate - rate) < 0.01 {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 2) {
                    Image(systemName: "gauge.with.needle")
                        .font(.system(size: iconSize, weight: .medium))
                    if abs(audioPlayer.playbackRate - 1.0) > 0.01 {
                        Text(formatShortRate(audioPlayer.playbackRate))
                            .font(.system(size: 10, weight: .semibold))
                            .monospacedDigit()
                    }
                }
                .foregroundStyle(abs(audioPlayer.playbackRate - 1.0) > 0.01 ? Color.white : Color.white.opacity(0.85))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Playback Speed")
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .liquidGlassCapsule(interactive: true)
    }

    private func formatRateLabel(_ rate: Double) -> String {
        if abs(rate - 1.0) < 0.01 {
            return "1× (Normal)"
        } else if rate.truncatingRemainder(dividingBy: 1.0) == 0 {
            return String(format: "%.0f×", rate)
        } else if (rate * 10).truncatingRemainder(dividingBy: 1.0) == 0 {
            return String(format: "%.1f×", rate)
        } else {
            return String(format: "%.2f×", rate)
        }
    }

    private func formatShortRate(_ rate: Double) -> String {
        if rate.truncatingRemainder(dividingBy: 1.0) == 0 {
            return String(format: "%.0f×", rate)
        } else if (rate * 10).truncatingRemainder(dividingBy: 1.0) == 0 {
            return String(format: "%.1f×", rate)
        } else {
            return String(format: "%.2f×", rate)
        }
    }

    private func formatZeroPaddedTime(_ seconds: Double) -> String {
        let sec = max(0, Int(seconds.rounded()))
        return String(format: "%02d:%02d", sec / 60, sec % 60)
    }
}
