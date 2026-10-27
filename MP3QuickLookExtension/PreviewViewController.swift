import Cocoa
import Quartz
import SwiftUI

final class TransparentHostingView<Content: View>: NSHostingView<Content> {
    override var isOpaque: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }
}

class PreviewViewController: NSViewController, QLPreviewingController {

    private var hostingView: TransparentHostingView<MP3PreviewView>?
    private var currentMetadata: MP3FileMetadata?
    private var currentAnalysis: MP3AnalysisResult?
    private var isAnalyzingDSP = false
    private var analysisTask: Task<Void, Never>?

    override var nibName: NSNib.Name? {
        return NSNib.Name("PreviewViewController")
    }

    override func loadView() {
        let initialView = makePreviewView(isLoadingMetadata: true, errorMessage: nil)
        let hosting = TransparentHostingView(rootView: initialView)
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.frame = NSRect(x: 0, y: 0, width: 320, height: 200)
        self.hostingView = hosting
        self.view = hosting
        self.preferredContentSize = NSSize(width: 520, height: 290)
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        analysisTask?.cancel()
        analysisTask = nil
    }

    func preparePreviewOfFile(at url: URL) async throws {
        await MainActor.run {
            self.analysisTask?.cancel()
            self.analysisTask = nil
            self.currentMetadata = nil
            self.currentAnalysis = nil
            self.isAnalyzingDSP = false
            self.refreshView(isLoadingMetadata: true, errorMessage: nil)
        }

        do {
            let meta = try await Task.detached(priority: .userInitiated) {
                try await MP3AudioAnalyzer.loadMetadata(url: url)
            }.value

            await MainActor.run {
                self.currentMetadata = meta
                self.startBackgroundAnalysis(for: meta)
            }
        } catch {
            await MainActor.run {
                self.refreshView(isLoadingMetadata: false, errorMessage: error.localizedDescription)
            }
        }
    }

    @MainActor
    private func startBackgroundAnalysis(for meta: MP3FileMetadata) {
        analysisTask?.cancel()
        isAnalyzingDSP = true
        refreshView(isLoadingMetadata: false, errorMessage: nil)

        analysisTask = Task {
            do {
                let result = try await Task.detached(priority: .utility) {
                    try await MP3AudioAnalyzer.analyze(url: meta.fileURL, existingMetadata: meta)
                }.value
                guard !Task.isCancelled else { return }

                await MainActor.run {
                    guard self.currentMetadata?.fileURL == meta.fileURL else { return }
                    self.currentAnalysis = result
                    self.isAnalyzingDSP = false
                    self.refreshView(isLoadingMetadata: false, errorMessage: nil)
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard self.currentMetadata?.fileURL == meta.fileURL else { return }
                    self.isAnalyzingDSP = false
                    self.refreshView(isLoadingMetadata: false, errorMessage: nil)
                }
            }
        }
    }

    @MainActor
    private func refreshView(isLoadingMetadata: Bool, errorMessage: String?) {
        hostingView?.rootView = makePreviewView(isLoadingMetadata: isLoadingMetadata, errorMessage: errorMessage)
    }

    @MainActor
    private func makePreviewView(isLoadingMetadata: Bool, errorMessage: String?) -> MP3PreviewView {
        MP3PreviewView(
            metadata: currentMetadata,
            analysisResult: currentAnalysis,
            isLoadingMetadata: isLoadingMetadata,
            isAnalyzingDSP: isAnalyzingDSP,
            errorMessage: errorMessage,
            autoPlayOnPreview: true,
            onAnalyzeRequested: { [weak self] in
                guard let self, let meta = self.currentMetadata else { return }
                self.startBackgroundAnalysis(for: meta)
            }
        )
    }
}
