import Foundation
import XCTest
@testable import DabMix

@MainActor
final class TrackAnalysisTests: XCTestCase {
    private let sampleRate: Double = 8_000

    private func makeTempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DabMixAnalysisTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeClickAudio(
        bpm: Double = 120,
        duration: TimeInterval = 4,
        offset: TimeInterval = 0.25
    ) -> AnalysisAudio {
        let frameCount = Int((duration * sampleRate).rounded())
        var samples = [Float](repeating: 0, count: frameCount)
        let interval = 60 / bpm
        let clickFrames = Int((0.03 * sampleRate).rounded())
        var beatTime = offset
        var beatIndex = 0
        while beatTime < duration {
            let start = Int((beatTime * sampleRate).rounded())
            for index in 0..<clickFrames where start + index < frameCount {
                let time = Double(index) / sampleRate
                let envelope = Float(exp(-time / 0.008))
                let sample = 0.8 * envelope * Float(sin(2 * Double.pi * 1_500 * time))
                samples[start + index] += sample
            }
            beatIndex += 1
            beatTime = offset + Double(beatIndex) * interval
        }
        return AnalysisAudio(sampleRate: sampleRate, samples: samples)
    }

    private func makeChordAudio(
        frequencies: [Double],
        duration: TimeInterval = 2
    ) -> AnalysisAudio {
        let frameCount = Int((duration * sampleRate).rounded())
        var samples = [Float](repeating: 0, count: frameCount)
        let amplitude = 0.25 / Float(max(1, frequencies.count))
        for index in 0..<frameCount {
            let time = Double(index) / sampleRate
            var value: Double = 0
            for frequency in frequencies {
                value += sin(2 * Double.pi * frequency * time)
            }
            samples[index] = amplitude * Float(value)
        }
        return AnalysisAudio(sampleRate: sampleRate, samples: samples)
    }

    func testSilentAudioHasZeroTempoAndKeyConfidence() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let analyzer = TrackAnalyzer(cacheDirectory: directory)
        let audio = AnalysisAudio(
            sampleRate: sampleRate,
            samples: [Float](repeating: 0, count: Int(sampleRate))
        )

        let analysis = try await analyzer.analyze(contentKey: "silence", audio: audio)

        XCTAssertEqual(analysis.algorithmVersion, TrackAnalysisAlgorithm.version)
        XCTAssertEqual(analysis.contentKey, "silence")
        XCTAssertEqual(analysis.duration, 1, accuracy: 1e-9)
        XCTAssertEqual(analysis.tempo.bpm, 0)
        XCTAssertEqual(analysis.tempo.confidence, 0)
        XCTAssertTrue(analysis.tempo.beatTimes.isEmpty)
        XCTAssertEqual(analysis.key.confidence, 0)
        XCTAssertEqual(analysis.energy.averageRMS, 0)
        XCTAssertEqual(analysis.energy.peak, 0)
        XCTAssertEqual(analysis.energy.confidence, 1)
        XCTAssertEqual(analysis.overallConfidence, 0)
        XCTAssertFalse(analysis.cuePoints.contains { $0.kind == .firstBeat })
        XCTAssertFalse(analysis.cuePoints.contains { $0.kind == .lastBeat })
        XCTAssertTrue(analysis.cuePoints.contains { $0.kind == .energyPeak })
    }

    func testClickTrackDetectsTempoBeatGridAndCuePoints() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let analyzer = TrackAnalyzer(cacheDirectory: directory)
        let audio = makeClickAudio(bpm: 120, duration: 4, offset: 0.25)

        let analysis = try await analyzer.analyze(contentKey: "click-120", audio: audio)

        XCTAssertEqual(analysis.tempo.bpm, 120, accuracy: 1)
        XCTAssertGreaterThan(analysis.tempo.confidence, 0.5)
        XCTAssertGreaterThanOrEqual(analysis.tempo.beatTimes.count, 7)
        XCTAssertEqual(analysis.tempo.beatTimes.first ?? -1, 0.25, accuracy: 0.03)
        XCTAssertEqual(analysis.tempo.beatTimes.last ?? -1, 3.75, accuracy: 0.03)
        for time in analysis.tempo.beatTimes {
            XCTAssertGreaterThanOrEqual(time, 0)
            XCTAssertLessThan(time, analysis.duration)
        }
        XCTAssertTrue(analysis.cuePoints.contains { cue in
            cue.kind == .firstBeat && abs(cue.time - (analysis.tempo.beatTimes.first ?? -1)) < 1e-9
        })
        XCTAssertTrue(analysis.cuePoints.contains { cue in
            cue.kind == .lastBeat && abs(cue.time - (analysis.tempo.beatTimes.last ?? -1)) < 1e-9
        })
    }

    func testMajorAndMinorTriadsDetectExpectedKey() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let analyzer = TrackAnalyzer(cacheDirectory: directory)
        let cMajor = makeChordAudio(frequencies: [261.63, 329.63, 392.00])
        let aMinor = makeChordAudio(frequencies: [220.00, 261.63, 329.63])

        let majorAnalysis = try await analyzer.analyze(contentKey: "c-major", audio: cMajor)
        let minorAnalysis = try await analyzer.analyze(contentKey: "a-minor", audio: aMinor)

        XCTAssertEqual(majorAnalysis.key.tonic, .c)
        XCTAssertEqual(majorAnalysis.key.mode, .major)
        XCTAssertGreaterThan(majorAnalysis.key.confidence, 0.3)
        XCTAssertEqual(minorAnalysis.key.tonic, .a)
        XCTAssertEqual(minorAnalysis.key.mode, .minor)
        XCTAssertGreaterThan(minorAnalysis.key.confidence, 0.3)
    }

    func testEnergyCurveTracksAmplitudeEnvelope() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let analyzer = TrackAnalyzer(cacheDirectory: directory)
        let frameCount = Int((2 * sampleRate).rounded())
        var samples = [Float](repeating: 0, count: frameCount)
        for index in 0..<frameCount {
            let time = Double(index) / sampleRate
            if time < 1 {
                samples[index] = 0.1
            } else {
                let progress = Float((time - 1) / 1)
                samples[index] = 0.2 + 0.6 * progress
            }
        }
        let audio = AnalysisAudio(sampleRate: sampleRate, samples: samples)

        let analysis = try await analyzer.analyze(contentKey: "energy-ramp", audio: audio)

        XCTAssertEqual(analysis.energy.confidence, 1)
        XCTAssertEqual(analysis.energy.peak, 0.8, accuracy: 0.01)
        XCTAssertGreaterThan(analysis.energy.averageRMS, 0.3)
        XCTAssertEqual(analysis.energy.samples.count, 8)
        XCTAssertEqual(analysis.energy.samples.first?.time, 0)
        XCTAssertEqual(analysis.energy.samples.last?.time ?? -1, 1.75, accuracy: 1e-9)
        XCTAssertLessThan(analysis.energy.samples.first?.rms ?? 1, 0.15)
        XCTAssertGreaterThan(analysis.energy.samples.last?.rms ?? 0, 0.7)
        let peakCue = analysis.cuePoints.first { $0.kind == .energyPeak }
        XCTAssertNotNil(peakCue)
        XCTAssertGreaterThan(peakCue?.time ?? 0, 1)
        XCTAssertEqual(peakCue?.confidence ?? -1, analysis.energy.confidence)
    }

    func testDeterminismAndLocalCacheReuse() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = makeClickAudio(bpm: 120, duration: 3)
        let analyzer = TrackAnalyzer(cacheDirectory: directory)

        let first = try await analyzer.analyze(contentKey: "track-1", audio: audio)
        let second = try await analyzer.analyze(contentKey: "track-1", audio: audio)
        XCTAssertEqual(first, second)

        let freshAnalyzer = TrackAnalyzer(cacheDirectory: directory)
        let cached = await freshAnalyzer.cachedAnalysis(for: "track-1")
        XCTAssertEqual(cached, first)
        let fromDisk = try await freshAnalyzer.analyze(
            contentKey: "track-1",
            audio: AnalysisAudio(sampleRate: sampleRate, samples: [0])
        )
        XCTAssertEqual(fromDisk, first)

        let cacheURL = AnalysisCacheNaming.fileURL(
            directory: directory,
            contentKey: "track-1",
            algorithmVersion: TrackAnalysisAlgorithm.version
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheURL.path))

        await freshAnalyzer.removeCachedAnalysis(for: "track-1")
        let missing = await freshAnalyzer.cachedAnalysis(for: "track-1")
        XCTAssertNil(missing)
    }

    func testCacheKeyIncludesAlgorithmVersionAndCorruptCacheRebuilds() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = makeClickAudio(bpm: 120, duration: 2)
        let analyzer = TrackAnalyzer(cacheDirectory: directory)
        let expected = try await analyzer.analyze(contentKey: "rebuild", audio: audio)

        let currentURL = AnalysisCacheNaming.fileURL(
            directory: directory,
            contentKey: "rebuild",
            algorithmVersion: TrackAnalysisAlgorithm.version
        )
        let staleURL = AnalysisCacheNaming.fileURL(
            directory: directory,
            contentKey: "rebuild",
            algorithmVersion: "0"
        )
        XCTAssertNotEqual(currentURL, staleURL)
        XCTAssertNotEqual(
            AnalysisCacheNaming.cacheKey(contentKey: "rebuild", algorithmVersion: "1"),
            AnalysisCacheNaming.cacheKey(contentKey: "rebuild", algorithmVersion: "2")
        )

        try Data("not-json".utf8).write(to: currentURL, options: .atomic)
        let rebuilt = try await analyzer.analyze(contentKey: "rebuild", audio: audio)
        XCTAssertEqual(rebuilt, expected)

        let staleAnalysis = TrackAnalysis(
            algorithmVersion: "0",
            contentKey: "rebuild",
            duration: 1,
            sampleRate: sampleRate,
            tempo: TempoEstimate(bpm: 0, confidence: 0),
            key: KeyEstimate(tonic: .c, mode: .major, confidence: 0),
            energy: EnergyEstimate(
                averageRMS: 0,
                peak: 0,
                confidence: 0,
                samples: []
            ),
            cuePoints: []
        )
        let staleData = try JSONEncoder().encode(staleAnalysis)
        try staleData.write(to: currentURL, options: .atomic)
        let versionMismatch = try await analyzer.analyze(contentKey: "rebuild", audio: audio)
        XCTAssertEqual(versionMismatch, expected)
    }

    func testAnalysisCancellationAndInputValidation() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let analyzer = TrackAnalyzer(cacheDirectory: directory)
        let audio = makeClickAudio(bpm: 120, duration: 2)

        do {
            _ = try await analyzer.analyze(contentKey: "", audio: audio)
            XCTFail("expected emptyContentKey")
        } catch let error as TrackAnalysisError {
            XCTAssertEqual(error.code, .emptyContentKey)
        }

        do {
            _ = try await analyzer.analyze(
                contentKey: "invalid-rate",
                audio: AnalysisAudio(sampleRate: 0, samples: [0.1])
            )
            XCTFail("expected invalidSampleRate")
        } catch let error as TrackAnalysisError {
            XCTAssertEqual(error.code, .invalidSampleRate)
        }

        do {
            _ = try await analyzer.analyze(
                contentKey: "empty",
                audio: AnalysisAudio(sampleRate: sampleRate, samples: [])
            )
            XCTFail("expected emptyAudio")
        } catch let error as TrackAnalysisError {
            XCTAssertEqual(error.code, .emptyAudio)
        }

        do {
            _ = try await analyzer.analyze(
                contentKey: "nan",
                audio: AnalysisAudio(sampleRate: sampleRate, samples: [0, .nan])
            )
            XCTFail("expected nonFiniteSample")
        } catch let error as TrackAnalysisError {
            XCTAssertEqual(error.code, .nonFiniteSample)
        }

        let task = Task {
            try await analyzer.analyze(contentKey: "cancel", audio: audio)
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // Expected cooperative cancellation.
        }
    }
}
