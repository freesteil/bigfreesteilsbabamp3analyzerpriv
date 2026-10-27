import Foundation
import AVFoundation
import Accelerate

// MARK: - Models

nonisolated struct PitchClassEnergy: Identifiable, Sendable {
    let id: Int
    let name: String
    let energy: Double
    let isScaleTone: Bool
    let isRoot: Bool
}

nonisolated struct MP3FileMetadata: Sendable {
    let fileURL: URL
    let fileName: String
    let title: String
    let artist: String
    let album: String
    let genre: String?
    let year: String?
    let trackNumber: String?
    let artworkData: Data?
    let fileSizeFormatted: String
    let durationSeconds: Double
    let durationFormatted: String
    let sampleRate: Double
    let channelCount: Int
    let estimatedBitrateKbps: Int
    let taggedKey: String?
    let taggedBPM: Double?
}

nonisolated struct MP3AnalysisResult: Sendable {
    let metadata: MP3FileMetadata

    // Musical Key Results
    let musicalKey: String
    let shortKey: String
    let rootNoteName: String
    let modeName: String
    let camelotCode: String
    let openKeyCode: String
    let relativeKey: String
    let keyConfidence: Double
    let pitchClassEnergies: [PitchClassEnergy]

    // BPM / Tempo Results
    let bpm: Double
    let bpmFormatted: String
    let bpmRounded: Int
    let halfTimeBPM: Double
    let doubleTimeBPM: Double
    let bpmConfidence: Double
    let tempoCategory: String

    // Audio Signal Metrics
    let waveformSamples: [Float]
    let peakDBFS: Double
    let rmsDBFS: Double
    let analysisDurationMs: Int
}

nonisolated enum MP3AnalyzerError: LocalizedError, Sendable {
    case unreadableAudioFile(String)
    case emptyAudioTrack

    var errorDescription: String? {
        switch self {
        case .unreadableAudioFile(let reason):
            return "Unable to decode audio file: \(reason)"
        case .emptyAudioTrack:
            return "The audio file contains no decodable PCM audio frames."
        }
    }
}

// MARK: - Key Profiles & Notation Tables

nonisolated enum MusicalKeyTables {
    static let noteNames = ["C", "C♯", "D", "E♭", "E", "F", "F♯", "G", "A♭", "A", "B♭", "B"]
    static let majorCamelot = ["8B", "3B", "10B", "5B", "12B", "7B", "2B", "9B", "4B", "11B", "6B", "1B"]
    static let minorCamelot = ["5A", "12A", "7A", "2A", "9A", "4A", "11A", "6A", "1A", "8A", "3A", "10A"]
    static let majorOpenKey = ["1d", "8d", "3d", "10d", "5d", "12d", "7d", "2d", "9d", "4d", "11d", "6d"]
    static let minorOpenKey = ["10m", "5m", "12m", "7m", "2m", "9m", "4m", "11m", "6m", "1m", "8m", "3m"]

    static let majorProfile: [Double] = [
        6.50, 2.15, 3.50, 2.30, 4.65, 4.15, 2.45, 5.45, 2.35, 3.70, 2.25, 3.05
    ]
    static let minorProfile: [Double] = [
        6.45, 2.55, 3.55, 5.45, 2.55, 3.60, 2.50, 5.10, 4.10, 2.65, 3.65, 3.00
    ]

    static let majorScaleIntervals: Set<Int> = [0, 2, 4, 5, 7, 9, 11]
    static let minorScaleIntervals: Set<Int> = [0, 2, 3, 5, 7, 8, 10]
}

// MARK: - Analyzer

nonisolated enum MP3AudioAnalyzer {

    /// Fast ID3 & audio header inspection without running heavy DSP.
    static func loadMetadata(url: URL) async throws -> MP3FileMetadata {
        let hasSecurityScope = url.startAccessingSecurityScopedResource()
        defer {
            if hasSecurityScope {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let extracted = await extractID3Metadata(from: url)
        let fileAttributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let fileSizeBytes = (fileAttributes?[.size] as? NSNumber)?.int64Value ?? 0
        let fileSizeFormatted = ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file)

        var sampleRate = 44100.0
        var channelCount = 2
        var durationSeconds = extracted.durationSeconds

        if let audioFile = try? AVAudioFile(forReading: url) {
            let fmt = audioFile.processingFormat
            if fmt.sampleRate > 0 {
                sampleRate = fmt.sampleRate
                durationSeconds = Double(audioFile.length) / fmt.sampleRate
            }
            channelCount = max(1, Int(fmt.channelCount))
        }

        let estimatedBitrateKbps: Int
        if durationSeconds > 0.1 {
            estimatedBitrateKbps = max(32, Int((Double(fileSizeBytes * 8) / (durationSeconds * 1000.0)).rounded()))
        } else {
            estimatedBitrateKbps = 0
        }

        return MP3FileMetadata(
            fileURL: url,
            fileName: url.lastPathComponent,
            title: extracted.title ?? url.deletingPathExtension().lastPathComponent,
            artist: extracted.artist ?? "Unknown Artist",
            album: extracted.album ?? "Unknown Album",
            genre: extracted.genre,
            year: extracted.year,
            trackNumber: extracted.trackNumber,
            artworkData: extracted.artworkData,
            fileSizeFormatted: fileSizeFormatted,
            durationSeconds: durationSeconds,
            durationFormatted: formatDuration(durationSeconds),
            sampleRate: sampleRate,
            channelCount: channelCount,
            estimatedBitrateKbps: estimatedBitrateKbps,
            taggedKey: extracted.taggedKey,
            taggedBPM: extracted.taggedBPM
        )
    }

    /// Runs full DSP Key & BPM analysis.
    static func analyze(url: URL, existingMetadata: MP3FileMetadata? = nil) async throws -> MP3AnalysisResult {
        let startTime = CFAbsoluteTimeGetCurrent()

        let hasSecurityScope = url.startAccessingSecurityScopedResource()
        defer {
            if hasSecurityScope {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let meta: MP3FileMetadata
        if let existingMetadata {
            meta = existingMetadata
        } else {
            meta = try await loadMetadata(url: url)
        }

        let decoded = try decodeAudioWindow(from: url)

        let bpmEstimate = detectBPM(
            samples: decoded.monoSamples,
            sampleRate: decoded.decimatedSampleRate,
            taggedBPM: meta.taggedBPM
        )

        let keyEstimate = detectMusicalKey(
            samples: decoded.monoSamples,
            sampleRate: decoded.decimatedSampleRate
        )

        let elapsedMs = max(1, Int(((CFAbsoluteTimeGetCurrent() - startTime) * 1000.0).rounded()))

        return MP3AnalysisResult(
            metadata: meta,
            musicalKey: keyEstimate.fullKeyName,
            shortKey: keyEstimate.shortKeyName,
            rootNoteName: keyEstimate.rootNoteName,
            modeName: keyEstimate.modeName,
            camelotCode: keyEstimate.camelotCode,
            openKeyCode: keyEstimate.openKeyCode,
            relativeKey: keyEstimate.relativeKeyName,
            keyConfidence: keyEstimate.confidence,
            pitchClassEnergies: keyEstimate.pitchClassEnergies,
            bpm: bpmEstimate.bpm,
            bpmFormatted: String(format: "%.1f", bpmEstimate.bpm),
            bpmRounded: Int(bpmEstimate.bpm.rounded()),
            halfTimeBPM: (bpmEstimate.bpm * 0.5 * 10.0).rounded() / 10.0,
            doubleTimeBPM: (bpmEstimate.bpm * 2.0 * 10.0).rounded() / 10.0,
            bpmConfidence: bpmEstimate.confidence,
            tempoCategory: classifyTempo(bpm: bpmEstimate.bpm),
            waveformSamples: decoded.waveformOverview,
            peakDBFS: decoded.peakDBFS,
            rmsDBFS: decoded.rmsDBFS,
            analysisDurationMs: elapsedMs
        )
    }

    /// Synthesizes a test audio track for demo previewing.
    static func generateDemoAudioFile(
        bpm: Double,
        rootPitchClass: Int,
        isMinor: Bool,
        label: String
    ) throws -> URL {
        let sampleRate = 44100.0
        let durationSeconds = 16.0
        let totalFrames = Int(sampleRate * durationSeconds)

        let tempDir = FileManager.default.temporaryDirectory
        let safeLabel = label.replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: "/", with: "-")
        let fileURL = tempDir.appendingPathComponent("Demo_\(safeLabel).wav")
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try? FileManager.default.removeItem(at: fileURL)
        }

        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2),
              let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalFrames)) else {
            throw MP3AnalyzerError.unreadableAudioFile("Failed to create demo audio buffer.")
        }
        pcmBuffer.frameLength = AVAudioFrameCount(totalFrames)

        let ch0 = pcmBuffer.floatChannelData![0]
        let ch1 = pcmBuffer.floatChannelData![1]

        let thirdInterval = isMinor ? 3 : 4
        let sixthOrSeventh = isMinor ? 10 : 9
        let semitoneOffsets = [0, thirdInterval, 7, 12, sixthOrSeventh]

        let rootMidi = 48 + rootPitchClass
        let freqs: [Double] = semitoneOffsets.map { offset in
            440.0 * pow(2.0, Double(rootMidi + offset - 69) / 12.0)
        }
        let weights: [Double] = [0.42, 0.26, 0.28, 0.22, 0.14]
        let beatPeriod = 60.0 / bpm

        for i in 0..<totalFrames {
            let t = Double(i) / sampleRate
            let beatPhase = fmod(t, beatPeriod) / beatPeriod
            let halfBeatPhase = fmod(t, beatPeriod * 0.5) / (beatPeriod * 0.5)

            let kickEnv = exp(-beatPhase * 9.5)
            let kickFreq = 52.0 + 110.0 * exp(-beatPhase * 28.0)
            let kick = kickEnv * sin(2.0 * .pi * kickFreq * beatPhase * beatPeriod)

            let hatEnv = exp(-halfBeatPhase * 22.0)
            let hat = 0.12 * hatEnv * sin(2.0 * .pi * 3400.0 * t) * sin(2.0 * .pi * 513.0 * t)

            let sidechain = 0.55 + 0.45 * (1.0 - exp(-beatPhase * 4.5))
            var harmony = 0.0
            for (idx, f) in freqs.enumerated() {
                let fundamental = sin(2.0 * .pi * f * t)
                let secondHarmonic = 0.35 * sin(2.0 * .pi * (f * 2.0) * t)
                harmony += weights[idx] * (fundamental + secondHarmonic)
            }

            let sample = Float(max(-0.95, min(0.95, 0.48 * kick + hat + 0.36 * sidechain * harmony)))
            ch0[i] = sample
            ch1[i] = sample * 0.98
        }

        let outFile = try AVAudioFile(
            forWriting: fileURL,
            settings: format.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        try outFile.write(from: pcmBuffer)
        return fileURL
    }

    // MARK: - Audio Decoding

    private struct DecodedAudioWindow: Sendable {
        let monoSamples: [Float]
        let decimatedSampleRate: Double
        let waveformOverview: [Float]
        let peakDBFS: Double
        let rmsDBFS: Double
    }

    private static func decodeAudioWindow(from url: URL) throws -> DecodedAudioWindow {
        let audioFile: AVAudioFile
        do {
            audioFile = try AVAudioFile(forReading: url)
        } catch {
            throw MP3AnalyzerError.unreadableAudioFile(error.localizedDescription)
        }

        let format = audioFile.processingFormat
        let originalSampleRate = format.sampleRate
        let channelCount = Int(format.channelCount)
        let totalFrames = Int64(audioFile.length)

        guard totalFrames > 0, originalSampleRate > 0 else {
            throw MP3AnalyzerError.emptyAudioTrack
        }

        let durationSeconds = Double(totalFrames) / originalSampleRate
        let decimationFactor = max(1, Int((originalSampleRate / 11025.0).rounded()))
        let decimatedSampleRate = originalSampleRate / Double(decimationFactor)

        let maxAnalysisDuration: Double = 54.0
        let maxFramesToRead = min(totalFrames, Int64(maxAnalysisDuration * originalSampleRate))
        let startFrame: Int64
        if durationSeconds > 70.0 {
            startFrame = min(Int64(Double(totalFrames) * 0.22), totalFrames - maxFramesToRead)
        } else {
            startFrame = 0
        }

        audioFile.framePosition = startFrame

        let chunkCapacity: AVAudioFrameCount = 32768
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkCapacity) else {
            throw MP3AnalyzerError.unreadableAudioFile("Could not allocate PCM buffer.")
        }

        let expectedSamples = Int(maxFramesToRead / Int64(decimationFactor)) + 1024
        var monoSamples: [Float] = []
        monoSamples.reserveCapacity(max(1024, expectedSamples))

        var framesReadTotal: Int64 = 0
        var decimationRemainder = 0
        var globalPeak: Float = 1e-7
        var sumSquares: Double = 0.0
        var totalMeasuredSamples: Int64 = 0

        while framesReadTotal < maxFramesToRead {
            let remaining = maxFramesToRead - framesReadTotal
            let framesToRead = AVAudioFrameCount(min(Int64(chunkCapacity), remaining))
            do {
                try audioFile.read(into: buffer, frameCount: framesToRead)
            } catch {
                break
            }

            let actualFrames = Int(buffer.frameLength)
            if actualFrames == 0 { break }
            framesReadTotal += Int64(actualFrames)

            guard let channelData = buffer.floatChannelData else { break }
            let ch0 = channelData[0]
            let ch1 = channelCount > 1 ? channelData[1] : nil

            var idx = decimationRemainder
            while idx < actualFrames {
                let endIdx = min(actualFrames, idx + decimationFactor)
                let count = endIdx - idx
                var acc: Float = 0.0
                if let ch1 {
                    for i in idx..<endIdx {
                        acc += 0.5 * (ch0[i] + ch1[i])
                    }
                } else {
                    for i in idx..<endIdx {
                        acc += ch0[i]
                    }
                }
                let sample = acc / Float(count)
                monoSamples.append(sample)

                let absVal = abs(sample)
                if absVal > globalPeak { globalPeak = absVal }
                sumSquares += Double(sample * sample)
                totalMeasuredSamples += 1

                idx += decimationFactor
            }
            decimationRemainder = idx - actualFrames
        }

        guard !monoSamples.isEmpty else {
            throw MP3AnalyzerError.emptyAudioTrack
        }

        let rms = sqrt(sumSquares / Double(max(1, totalMeasuredSamples)))
        let peakDBFS = max(-96.0, 20.0 * log10(Double(max(globalPeak, 1e-5))))
        let rmsDBFS = max(-96.0, 20.0 * log10(max(rms, 1e-5)))

        let barCount = 64
        var waveformOverview = [Float](repeating: 0.08, count: barCount)
        let samplesPerBar = max(1, monoSamples.count / barCount)
        var maxBarValue: Float = 1e-5

        for bar in 0..<barCount {
            let start = bar * samplesPerBar
            let end = min(monoSamples.count, start + samplesPerBar)
            if start < end {
                var sumSq: Float = 0
                monoSamples.withUnsafeBufferPointer { ptr in
                    vDSP_svesq(ptr.baseAddress! + start, 1, &sumSq, vDSP_Length(end - start))
                }
                let barRMS = sqrt(sumSq / Float(end - start))
                waveformOverview[bar] = barRMS
                if barRMS > maxBarValue { maxBarValue = barRMS }
            }
        }

        for bar in 0..<barCount {
            waveformOverview[bar] = max(0.08, min(1.0, waveformOverview[bar] / maxBarValue))
        }

        return DecodedAudioWindow(
            monoSamples: monoSamples,
            decimatedSampleRate: decimatedSampleRate,
            waveformOverview: waveformOverview,
            peakDBFS: peakDBFS,
            rmsDBFS: rmsDBFS
        )
    }

    // MARK: - High-Precision Multi-Band BPM Detection

    private struct BPMEstimate: Sendable {
        let bpm: Double
        let confidence: Double
    }

    private static func detectBPM(samples: [Float], sampleRate: Double, taggedBPM: Double?) -> BPMEstimate {
        // High temporal resolution: hopSize = 64 (~5.8 ms per frame at 11,025 Hz -> ~172.27 Hz envelope rate)
        let frameSize = 512
        let hopSize = 64
        guard samples.count > frameSize * 8 else {
            return BPMEstimate(bpm: taggedBPM ?? 120.0, confidence: 0.0)
        }

        let envelopeRate = sampleRate / Double(hopSize)
        let numFrames = (samples.count - frameSize) / hopSize

        var window = [Float](repeating: 0, count: frameSize)
        vDSP_hann_window(&window, vDSP_Length(frameSize), Int32(vDSP_HANN_NORM))

        guard let dftSetup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(frameSize), .FORWARD) else {
            return BPMEstimate(bpm: taggedBPM ?? 120.0, confidence: 0.0)
        }
        defer { vDSP_DFT_DestroySetup(dftSetup) }

        var realIn = [Float](repeating: 0, count: frameSize)
        let imagIn = [Float](repeating: 0, count: frameSize)
        var realOut = [Float](repeating: 0, count: frameSize)
        var imagOut = [Float](repeating: 0, count: frameSize)
        let halfBins = frameSize / 2
        var prevMag = [Float](repeating: 0, count: halfBins)

        // Multi-band spectral flux: Sub/Kick (bins 1...8, ~20-180Hz), Low-Mid Snare/Body (bins 9...36), Hi-Hat/Transient (bins 37..<halfBins)
        var onsetEnvelope = [Float](repeating: 0, count: numFrames)

        samples.withUnsafeBufferPointer { samplePtr in
            for frame in 0..<numFrames {
                let offset = frame * hopSize
                vDSP_vmul(samplePtr.baseAddress! + offset, 1, window, 1, &realIn, 1, vDSP_Length(frameSize))
                vDSP_DFT_Execute(dftSetup, realIn, imagIn, &realOut, &imagOut)

                var lowFlux: Float = 0.0
                var midFlux: Float = 0.0
                var highFlux: Float = 0.0

                for bin in 1..<halfBins {
                    let mag = log1pf(18.0 * hypotf(realOut[bin], imagOut[bin]))
                    let diff = mag - prevMag[bin]
                    if diff > 0 {
                        if bin <= 8 {
                            lowFlux += diff
                        } else if bin <= 36 {
                            midFlux += diff
                        } else {
                            highFlux += diff
                        }
                    }
                    prevMag[bin] = mag
                }
                // Emphasize low-end kick pulse while retaining snare & percussive transients
                onsetEnvelope[frame] = 2.2 * lowFlux + 1.2 * midFlux + 0.55 * highFlux
            }
        }

        // Adaptive moving average threshold (0.3s window) + half-wave rectification
        let localRadius = max(3, Int(envelopeRate * 0.18))
        var cleaned = [Float](repeating: 0, count: numFrames)
        var prefixSum = [Double](repeating: 0, count: numFrames + 1)
        for i in 0..<numFrames {
            prefixSum[i + 1] = prefixSum[i] + Double(onsetEnvelope[i])
        }
        for i in 0..<numFrames {
            let lo = max(0, i - localRadius)
            let hi = min(numFrames - 1, i + localRadius)
            let mean = Float((prefixSum[hi + 1] - prefixSum[lo]) / Double(hi - lo + 1))
            cleaned[i] = max(0.0, onsetEnvelope[i] - mean)
        }

        // Gaussian-like 5-tap smoothing on the onset envelope
        var smoothed = cleaned
        if numFrames > 6 {
            for i in 2..<(numFrames - 2) {
                smoothed[i] = 0.1 * cleaned[i - 2] + 0.25 * cleaned[i - 1] + 0.3 * cleaned[i] + 0.25 * cleaned[i + 1] + 0.1 * cleaned[i + 2]
            }
        }

        let minLag = max(2, Int(floor((60.0 * envelopeRate) / 220.0)))
        let maxLag = min(numFrames / 2, Int(ceil((60.0 * envelopeRate) / 28.0)))
        guard maxLag > minLag else {
            return BPMEstimate(bpm: taggedBPM ?? 120.0, confidence: 0.2)
        }

        var autocorr = [Double](repeating: 0, count: maxLag + 1)
        smoothed.withUnsafeBufferPointer { ptr in
            for lag in minLag...maxLag {
                var dot: Float = 0
                let count = numFrames - lag
                vDSP_dotpr(ptr.baseAddress!, 1, ptr.baseAddress! + lag, 1, &dot, vDSP_Length(count))
                // Normalize by overlap count so longer lags (slower BPMs) are unbiased
                autocorr[lag] = Double(dot) / Double(max(1, count))
            }
        }

        // Detrend autocorrelation baseline and normalize by max
        let maxAuto = autocorr[minLag...maxLag].max() ?? 1.0
        guard maxAuto > 1e-7 else {
            return BPMEstimate(bpm: taggedBPM ?? 120.0, confidence: 0.0)
        }
        for lag in minLag...maxLag {
            autocorr[lag] /= maxAuto
        }

        // Parabolic / cubic-like fractional lag lookup
        func interpolatedAutocorr(at lag: Double) -> Double {
            let idx = Int(lag.rounded())
            guard idx > minLag, idx < maxLag else { return 0.0 }
            let delta = lag - Double(idx)
            let y0 = autocorr[idx]
            let ym1 = autocorr[idx - 1]
            let yp1 = autocorr[idx + 1]
            return y0 + 0.5 * delta * (yp1 - ym1) + 0.5 * delta * delta * (yp1 - 2.0 * y0 + ym1)
        }

        // Evaluate candidate BPMs from 66.0 to 180.0 in 0.05 BPM steps
        let minBPM = 66.0
        let maxBPM = 180.0
        let stepBPM = 0.05
        let numCandidates = Int(((maxBPM - minBPM) / stepBPM).rounded()) + 1

        var bestBPM = 120.0
        var bestScore = -1.0
        var scoreSum = 0.0

        for i in 0..<numCandidates {
            let candidateBPM = minBPM + Double(i) * stepBPM
            let baseLag = (60.0 * envelopeRate) / candidateBPM

            // Sample small neighborhood peak around each harmonic to tolerate slight tempo drift
            func peakAround(_ centerLag: Double, radius: Double = 0.65) -> Double {
                let c = interpolatedAutocorr(at: centerLag)
                let l = interpolatedAutocorr(at: centerLag - radius)
                let r = interpolatedAutocorr(at: centerLag + radius)
                return max(c, max(l, r))
            }

            let r1 = peakAround(baseLag, radius: 0.5)
            let r2 = peakAround(baseLag * 2.0, radius: 0.7)
            let r3 = peakAround(baseLag * 3.0, radius: 0.8)
            let r4 = peakAround(baseLag * 4.0, radius: 0.9)
            let rHalf = peakAround(baseLag * 0.5, radius: 0.4)

            let rawComb = 1.00 * r1 + 0.60 * r2 + 0.35 * r3 + 0.25 * r4 + 0.22 * rHalf

            // Gentle log-Gaussian prior centered at 120 BPM so 60..175 BPM beats half/double octave errors
            let logDiff = log2(candidateBPM / 120.0)
            let perceptualPrior = exp(-0.5 * (logDiff * logDiff) / (0.50 * 0.50))

            var score = rawComb * (0.78 + 0.22 * perceptualPrior)

            // If file has a valid ID3 TBPM tag near this candidate (or octave), boost slightly
            if let tagged = taggedBPM, tagged >= 50, tagged <= 200 {
                if abs(candidateBPM - tagged) < 1.2 {
                    score *= 1.15
                }
            }

            scoreSum += max(0.0, score)
            if score > bestScore {
                bestScore = score
                bestBPM = candidateBPM
            }
        }

        let meanScore = scoreSum / Double(max(1, numCandidates))
        let prominence = meanScore > 1e-6 ? (bestScore - meanScore) / meanScore : 0.0
        let confidence = min(0.99, max(0.30, prominence / 1.8))

        // Snap to integer BPM when within 0.22 BPM of an exact integer (since most studio tracks use integer BPM)
        let nearestInt = bestBPM.rounded()
        let finalBPM: Double
        if abs(bestBPM - nearestInt) <= 0.22 {
            finalBPM = nearestInt
        } else {
            finalBPM = (bestBPM * 10.0).rounded() / 10.0
        }

        return BPMEstimate(bpm: finalBPM, confidence: confidence)
    }

    // MARK: - Musical Key Detection

    private struct KeyEstimate: Sendable {
        let fullKeyName: String
        let shortKeyName: String
        let rootNoteName: String
        let modeName: String
        let camelotCode: String
        let openKeyCode: String
        let relativeKeyName: String
        let confidence: Double
        let pitchClassEnergies: [PitchClassEnergy]
    }

    private static func detectMusicalKey(samples: [Float], sampleRate: Double) -> KeyEstimate {
        let fftSize = 4096
        let hopSize = 2048
        guard samples.count >= fftSize,
              let dftSetup = vDSP_DFT_zop_CreateSetup(nil, vDSP_Length(fftSize), .FORWARD) else {
            return fallbackKeyEstimate()
        }
        defer { vDSP_DFT_DestroySetup(dftSetup) }

        var window = [Float](repeating: 0, count: fftSize)
        vDSP_hann_window(&window, vDSP_Length(fftSize), Int32(vDSP_HANN_NORM))

        let halfBins = fftSize / 2
        let minBin = max(1, Int(ceil(62.0 * Double(fftSize) / sampleRate)))
        let maxBin = min(halfBins - 2, Int(floor(2000.0 * Double(fftSize) / sampleRate)))

        guard maxBin > minBin else {
            return fallbackKeyEstimate()
        }

        struct BinWeight {
            let bin: Int
            let pitchClass: Int
            let weight: Double
        }

        var binWeights: [BinWeight] = []
        binWeights.reserveCapacity((maxBin - minBin + 1) * 2)

        for bin in minBin...maxBin {
            let freq = Double(bin) * sampleRate / Double(fftSize)
            let midi = 69.0 + 12.0 * log2(freq / 440.0)
            let nearestMidi = Int(midi.rounded())
            let deviation = abs(midi - Double(nearestMidi))
            if deviation < 0.48 {
                let gaussian = exp(-0.5 * (deviation * deviation) / (0.28 * 0.28))
                let octaveWeight = 1.0 / (1.0 + 0.12 * max(0.0, (midi - 48.0) / 12.0))
                let pitchClass = ((nearestMidi % 12) + 12) % 12
                binWeights.append(BinWeight(bin: bin, pitchClass: pitchClass, weight: gaussian * octaveWeight))
            }
        }

        var realIn = [Float](repeating: 0, count: fftSize)
        let imagIn = [Float](repeating: 0, count: fftSize)
        var realOut = [Float](repeating: 0, count: fftSize)
        var imagOut = [Float](repeating: 0, count: fftSize)
        var magnitudes = [Float](repeating: 0, count: halfBins)

        var chromaAccumulator = [Double](repeating: 0.0, count: 12)
        let numFrames = max(1, (samples.count - fftSize) / hopSize)

        samples.withUnsafeBufferPointer { samplePtr in
            for frame in 0..<numFrames {
                let offset = frame * hopSize
                vDSP_vmul(samplePtr.baseAddress! + offset, 1, window, 1, &realIn, 1, vDSP_Length(fftSize))
                vDSP_DFT_Execute(dftSetup, realIn, imagIn, &realOut, &imagOut)

                for bin in minBin...maxBin {
                    magnitudes[bin] = hypotf(realOut[bin], imagOut[bin])
                }

                for bw in binWeights {
                    let b = bw.bin
                    let mag = magnitudes[b]
                    if mag >= magnitudes[b - 1] && mag >= magnitudes[b + 1] {
                        let compressed = log1p(25.0 * Double(mag))
                        chromaAccumulator[bw.pitchClass] += compressed * bw.weight
                    }
                }
            }
        }

        let maxChroma = chromaAccumulator.max() ?? 1.0
        guard maxChroma > 1e-6 else {
            return fallbackKeyEstimate()
        }

        let normalizedChroma = chromaAccumulator.map { $0 / maxChroma }

        var bestRoot = 0
        var bestIsMinor = true
        var bestCorrelation = -2.0
        var secondBestCorrelation = -2.0

        for root in 0..<12 {
            let majorCorr = pearsonCorrelation(chroma: normalizedChroma, profile: MusicalKeyTables.majorProfile, shift: root)
            if majorCorr > bestCorrelation {
                secondBestCorrelation = bestCorrelation
                bestCorrelation = majorCorr
                bestRoot = root
                bestIsMinor = false
            } else if majorCorr > secondBestCorrelation {
                secondBestCorrelation = majorCorr
            }

            let minorCorr = pearsonCorrelation(chroma: normalizedChroma, profile: MusicalKeyTables.minorProfile, shift: root)
            if minorCorr > bestCorrelation {
                secondBestCorrelation = bestCorrelation
                bestCorrelation = minorCorr
                bestRoot = root
                bestIsMinor = true
            } else if minorCorr > secondBestCorrelation {
                secondBestCorrelation = minorCorr
            }
        }

        let rootName = MusicalKeyTables.noteNames[bestRoot]
        let modeName = bestIsMinor ? "Minor" : "Major"
        let fullKeyName = "\(rootName) \(modeName)"
        let shortKeyName = bestIsMinor ? "\(rootName)m" : rootName
        let camelotCode = bestIsMinor ? MusicalKeyTables.minorCamelot[bestRoot] : MusicalKeyTables.majorCamelot[bestRoot]
        let openKeyCode = bestIsMinor ? MusicalKeyTables.minorOpenKey[bestRoot] : MusicalKeyTables.majorOpenKey[bestRoot]

        let relativeKeyName: String
        if bestIsMinor {
            let relMajorRoot = (bestRoot + 3) % 12
            let relName = MusicalKeyTables.noteNames[relMajorRoot]
            let relCamelot = MusicalKeyTables.majorCamelot[relMajorRoot]
            relativeKeyName = "\(relName) Major (\(relCamelot))"
        } else {
            let relMinorRoot = (bestRoot + 9) % 12
            let relName = MusicalKeyTables.noteNames[relMinorRoot]
            let relCamelot = MusicalKeyTables.minorCamelot[relMinorRoot]
            relativeKeyName = "\(relName) Minor (\(relCamelot))"
        }

        let margin = max(0.0, bestCorrelation - secondBestCorrelation)
        let rawConfidence = 0.55 * max(0.0, bestCorrelation) + 0.45 * min(1.0, margin * 4.5)
        let confidence = min(0.99, max(0.30, rawConfidence))

        let scaleSet = bestIsMinor ? MusicalKeyTables.minorScaleIntervals : MusicalKeyTables.majorScaleIntervals
        let pitchClassEnergies: [PitchClassEnergy] = (0..<12).map { pc in
            let intervalFromRoot = ((pc - bestRoot) % 12 + 12) % 12
            return PitchClassEnergy(
                id: pc,
                name: MusicalKeyTables.noteNames[pc],
                energy: normalizedChroma[pc],
                isScaleTone: scaleSet.contains(intervalFromRoot),
                isRoot: pc == bestRoot
            )
        }

        return KeyEstimate(
            fullKeyName: fullKeyName,
            shortKeyName: shortKeyName,
            rootNoteName: rootName,
            modeName: modeName,
            camelotCode: camelotCode,
            openKeyCode: openKeyCode,
            relativeKeyName: relativeKeyName,
            confidence: confidence,
            pitchClassEnergies: pitchClassEnergies
        )
    }

    private static func pearsonCorrelation(chroma: [Double], profile: [Double], shift: Int) -> Double {
        let n = 12.0
        var sumX = 0.0
        var sumY = 0.0
        for i in 0..<12 {
            sumX += chroma[(i + shift) % 12]
            sumY += profile[i]
        }
        let meanX = sumX / n
        let meanY = sumY / n

        var num = 0.0
        var denX = 0.0
        var denY = 0.0
        for i in 0..<12 {
            let dx = chroma[(i + shift) % 12] - meanX
            let dy = profile[i] - meanY
            num += dx * dy
            denX += dx * dx
            denY += dy * dy
        }
        let denom = sqrt(denX * denY)
        guard denom > 1e-9 else { return 0.0 }
        return num / denom
    }

    private static func fallbackKeyEstimate() -> KeyEstimate {
        let energies = (0..<12).map { pc in
            PitchClassEnergy(
                id: pc,
                name: MusicalKeyTables.noteNames[pc],
                energy: 0.1,
                isScaleTone: MusicalKeyTables.minorScaleIntervals.contains(pc),
                isRoot: pc == 0
            )
        }
        return KeyEstimate(
            fullKeyName: "C Minor",
            shortKeyName: "Cm",
            rootNoteName: "C",
            modeName: "Minor",
            camelotCode: "5A",
            openKeyCode: "10m",
            relativeKeyName: "E♭ Major (5B)",
            confidence: 0.25,
            pitchClassEnergies: energies
        )
    }

    // MARK: - ID3 Metadata Extraction

    private struct ExtractedID3: Sendable {
        var title: String?
        var artist: String?
        var album: String?
        var genre: String?
        var year: String?
        var trackNumber: String?
        var artworkData: Data?
        var taggedKey: String?
        var taggedBPM: Double?
        var durationSeconds: Double = 0
    }

    private static func extractID3Metadata(from url: URL) async -> ExtractedID3 {
        var result = ExtractedID3()
        let asset = AVURLAsset(url: url)

        if let dur = try? await asset.load(.duration) {
            let secs = CMTimeGetSeconds(dur)
            if secs.isFinite && secs > 0 {
                result.durationSeconds = secs
            }
        }

        do {
            let formats = try await asset.load(.availableMetadataFormats)
            var allItems = (try? await asset.load(.metadata)) ?? []
            for fmt in formats {
                if let items = try? await asset.loadMetadata(for: fmt) {
                    allItems.append(contentsOf: items)
                }
            }

            for item in allItems {
                if let commonKey = item.commonKey {
                    switch commonKey {
                    case .commonKeyTitle:
                        if result.title == nil, let val = try? await item.load(.stringValue), !val.isEmpty {
                            result.title = val
                        }
                    case .commonKeyArtist, .commonKeyCreator:
                        if result.artist == nil, let val = try? await item.load(.stringValue), !val.isEmpty {
                            result.artist = val
                        }
                    case .commonKeyAlbumName:
                        if result.album == nil, let val = try? await item.load(.stringValue), !val.isEmpty {
                            result.album = val
                        }
                    case .commonKeyType:
                        if result.genre == nil, let val = try? await item.load(.stringValue), !val.isEmpty {
                            result.genre = val
                        }
                    case .commonKeyCreationDate:
                        if result.year == nil, let val = try? await item.load(.stringValue), !val.isEmpty {
                            result.year = String(val.prefix(4))
                        }
                    case .commonKeyArtwork:
                        if result.artworkData == nil, let data = try? await item.load(.dataValue), !data.isEmpty {
                            result.artworkData = data
                        }
                    default:
                        break
                    }
                }

                if let identifier = item.identifier?.rawValue.uppercased() {
                    if identifier.contains("TBPM") || identifier.contains("TMPO") {
                        if let str = try? await item.load(.stringValue), let bpmVal = Double(str.trimmingCharacters(in: .whitespaces)) {
                            result.taggedBPM = bpmVal
                        } else if let num = try? await item.load(.numberValue) {
                            result.taggedBPM = num.doubleValue
                        }
                    } else if identifier.contains("TKEY") {
                        if let str = try? await item.load(.stringValue), !str.isEmpty {
                            result.taggedKey = str
                        }
                    } else if identifier.contains("TCON") && result.genre == nil {
                        if let str = try? await item.load(.stringValue), !str.isEmpty {
                            result.genre = str
                        }
                    } else if (identifier.contains("TYER") || identifier.contains("TDRC")) && result.year == nil {
                        if let str = try? await item.load(.stringValue), !str.isEmpty {
                            result.year = String(str.prefix(4))
                        }
                    } else if identifier.contains("TRCK") && result.trackNumber == nil {
                        if let str = try? await item.load(.stringValue), !str.isEmpty {
                            result.trackNumber = str
                        }
                    }
                }
            }
        } catch {
        }

        return result
    }

    private static func classifyTempo(bpm: Double) -> String {
        switch bpm {
        case ..<85: return "Downtempo"
        case 85..<108: return "Midtempo"
        case 108..<120: return "Groove"
        case 120..<132: return "Upbeat / House"
        case 132..<148: return "Fast / Electronic"
        default: return "High Tempo"
        }
    }

    private static func formatDuration(_ seconds: Double) -> String {
        let totalSec = max(0, Int(seconds.rounded()))
        let mins = totalSec / 60
        let secs = totalSec % 60
        return String(format: "%d:%02d", mins, secs)
    }
}
