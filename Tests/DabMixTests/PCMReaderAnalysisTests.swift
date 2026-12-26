import AVFoundation
import DabPlayer
import XCTest
@testable import DabMix

final class PCMReaderAnalysisTests: XCTestCase {
    private let fixtureSampleRate: Double = 44_100

    private func makeTempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DabMixPCMReader-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func writeToneFLAC(
        named name: String,
        leftAmplitude: Float,
        rightAmplitude: Float,
        frequency: Double = 440,
        duration: TimeInterval = 1.5,
        in directory: URL
    ) throws -> URL {
        let url = directory.appendingPathComponent(name)
        let frameCount = Int((duration * fixtureSampleRate).rounded())
        let format = AVAudioFormat(
            standardFormatWithSampleRate: fixtureSampleRate,
            channels: 2
        )!
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatFLAC,
            AVSampleRateKey: fixtureSampleRate,
            AVNumberOfChannelsKey: 2
        ]
        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        let buffer = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(frameCount)
        )!
        buffer.frameLength = AVAudioFrameCount(frameCount)
        let left = buffer.floatChannelData![0]
        let right = buffer.floatChannelData![1]
        for index in 0..<frameCount {
            let time = Double(index) / fixtureSampleRate
            let wave = Float(sin(2 * Double.pi * frequency * time))
            left[index] = leftAmplitude * wave
            right[index] = rightAmplitude * wave
        }
        try file.write(from: buffer)
        return url
    }

    func testReaderAnalyzesStandaloneMonoAndStereoChunksAndCacheHitCancelsReader() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixtureURL = try writeToneFLAC(
            named: "tone.flac",
            leftAmplitude: 0.4,
            rightAmplitude: 0.2,
            in: directory
        )
        let entry = AudioEntry(id: "tone", source: .file(url: fixtureURL))

        let monoReader = DabPCMReader.open(
            entry: entry,
            options: DabPCMReaderOptions(
                channelLayout: .mono,
                maximumChunkFrames: 1_024,
                maximumBufferedFrames: 8_192
            )
        )
        let analyzerMono = TrackAnalyzer(cacheDirectory: directory.appendingPathComponent("cache-mono"))
        let monoAnalysis = try await analyzerMono.analyze(
            contentKey: "tone-key",
            reader: monoReader
        )
        XCTAssertEqual(monoAnalysis.contentKey, "tone-key")
        XCTAssertEqual(monoAnalysis.algorithmVersion, TrackAnalysisAlgorithm.version)
        XCTAssertEqual(monoAnalysis.duration, 1.5, accuracy: 0.02)
        XCTAssertEqual(monoAnalysis.sampleRate, fixtureSampleRate, accuracy: 1e-9)
        XCTAssertEqual(monoAnalysis.energy.peak, 0.3, accuracy: 0.01)
        XCTAssertEqual(monoAnalysis.energy.averageRMS, 0.3 / sqrt(2), accuracy: 0.01)

        let stereoReader = DabPCMReader.open(
            entry: entry,
            options: DabPCMReaderOptions(
                channelLayout: .stereo,
                maximumChunkFrames: 2_048,
                maximumBufferedFrames: 8_192
            )
        )
        let analyzerStereo = TrackAnalyzer(cacheDirectory: directory.appendingPathComponent("cache-stereo"))
        let stereoAnalysis = try await analyzerStereo.analyze(
            contentKey: "tone-key",
            reader: stereoReader
        )
        XCTAssertEqual(stereoAnalysis, monoAnalysis)

        let cachedReader = DabPCMReader.open(
            entry: entry,
            options: DabPCMReaderOptions(channelLayout: .mono)
        )
        let cached = try await analyzerMono.analyze(
            contentKey: "tone-key",
            reader: cachedReader
        )
        XCTAssertEqual(cached, monoAnalysis)
        let chunkAfterCacheHit = try await cachedReader.nextChunk()
        XCTAssertNil(chunkAfterCacheHit)
    }

    func testReaderForwardsProviderErrors() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let analyzer = TrackAnalyzer(cacheDirectory: directory)
        let missingURL = directory.appendingPathComponent("missing.flac")
        let reader = DabPCMReader.open(
            entry: AudioEntry(id: "missing", source: .file(url: missingURL)),
            options: DabPCMReaderOptions(channelLayout: .mono)
        )
        do {
            _ = try await analyzer.analyze(contentKey: "missing-key", reader: reader)
            XCTFail("expected DabPCMReaderError")
        } catch let error as DabPCMReaderError {
            XCTAssertFalse(error.message.isEmpty)
            XCTAssertFalse(error.code == .cancelled)
        }
    }

    func testChunkValidationDownmixAndMalformedSequences() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let analyzer = TrackAnalyzer(cacheDirectory: directory)

        let validChunks = [
            DabPCMChunk(
                left: [0.5, 0.5],
                right: [0.1, 0.1],
                sampleRate: 8_000,
                startFrame: 0
            ),
            DabPCMChunk(
                left: [0.5, 0.5],
                right: [0.1, 0.1],
                sampleRate: 8_000,
                startFrame: 2
            )
        ]
        let analysis = try await analyzer.analyze(
            contentKey: "valid-chunks",
            chunks: validChunks
        )
        XCTAssertEqual(analysis.duration, 4.0 / 8_000, accuracy: 1e-12)
        XCTAssertEqual(analysis.sampleRate, 8_000)
        XCTAssertEqual(analysis.energy.averageRMS, 0.3, accuracy: 1e-6)
        XCTAssertEqual(analysis.energy.peak, 0.3, accuracy: 1e-6)

        let monoChunk = DabPCMChunk(
            left: [0.25, 0.25],
            sampleRate: 8_000,
            startFrame: 0
        )
        let monoAnalysis = try await analyzer.analyze(
            contentKey: "mono-chunk",
            chunks: [monoChunk]
        )
        XCTAssertEqual(monoAnalysis.energy.averageRMS, 0.25, accuracy: 1e-6)

        func assertInvalid(
            _ chunks: [DabPCMChunk],
            code: TrackAnalysisError.Code = .invalidReaderAudio,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async {
            let contentKey = "invalid-\(UUID().uuidString)"
            do {
                _ = try await analyzer.analyze(contentKey: contentKey, chunks: chunks)
                XCTFail("expected TrackAnalysisError", file: file, line: line)
            } catch let error as TrackAnalysisError {
                XCTAssertEqual(error.code, code, file: file, line: line)
            } catch {
                XCTFail("unexpected error \(error)", file: file, line: line)
            }
        }

        await assertInvalid([], code: .emptyAudio)
        await assertInvalid([DabPCMChunk(
            left: [0.1],
            sampleRate: 8_000,
            startFrame: 1
        )])
        await assertInvalid([
            DabPCMChunk(left: [0.1, 0.2], sampleRate: 8_000, startFrame: 0),
            DabPCMChunk(left: [0.1], sampleRate: 8_000, startFrame: 3)
        ])
        await assertInvalid([
            DabPCMChunk(left: [0.1], sampleRate: 8_000, startFrame: 0),
            DabPCMChunk(left: [0.1], sampleRate: 16_000, startFrame: 1)
        ])
        await assertInvalid([DabPCMChunk(
            left: [0.1, 0.1],
            right: [0.1],
            sampleRate: 8_000,
            startFrame: 0
        )])
        await assertInvalid([DabPCMChunk(
            left: [],
            sampleRate: 8_000,
            startFrame: 0
        )])
        await assertInvalid([DabPCMChunk(
            left: [0.1],
            sampleRate: 0,
            startFrame: 0
        )])
        await assertInvalid(
            [DabPCMChunk(left: [.nan], sampleRate: 8_000, startFrame: 0)],
            code: .nonFiniteSample
        )
    }

    func testReaderAnalysisCancellationCancelsReader() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fixtureURL = try writeToneFLAC(
            named: "cancel.flac",
            leftAmplitude: 0.25,
            rightAmplitude: 0.25,
            duration: 2.0,
            in: directory
        )
        let analyzer = TrackAnalyzer(cacheDirectory: directory.appendingPathComponent("cache"))
        let reader = DabPCMReader.open(
            entry: AudioEntry(id: "cancel", source: .file(url: fixtureURL)),
            options: DabPCMReaderOptions(channelLayout: .mono)
        )
        let task = Task {
            try await analyzer.analyze(contentKey: "cancel-key", reader: reader)
        }
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected CancellationError")
        } catch is CancellationError {
            // Expected cooperative cancellation.
        }
        let next = try await reader.nextChunk()
        XCTAssertNil(next)
    }
}
