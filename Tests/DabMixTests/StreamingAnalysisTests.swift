import DabPlayer
import Foundation
import XCTest
@testable import DabMix

final class StreamingAnalysisTests: XCTestCase {
    private let sampleRate: Double = 8_000

    private func makeTempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DabMixStreamingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeClickAudio(
        bpm: Double = 120,
        duration: TimeInterval = 4,
        offset: TimeInterval = 0.25
    ) -> [Float] {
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
        return samples
    }

    func testChunkedStreamingMatchesWholeAudioRegardlessOfChunkBoundaries() async throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let analyzer = TrackAnalyzer(cacheDirectory: directory)
        let samples = makeClickAudio(bpm: 120, duration: 4, offset: 0.25)
        let whole = try await analyzer.analyze(
            contentKey: "whole",
            audio: AnalysisAudio(sampleRate: sampleRate, samples: samples)
        )

        var chunks: [DabPCMChunk] = []
        let sizes = [1, 7, 31, 256, 1_024, 4_096, 17]
        var start = 0
        var sizeIndex = 0
        while start < samples.count {
            let count = min(sizes[sizeIndex % sizes.count], samples.count - start)
            chunks.append(DabPCMChunk(
                left: Array(samples[start..<(start + count)]),
                sampleRate: sampleRate,
                startFrame: Int64(start)
            ))
            start += count
            sizeIndex += 1
        }
        let chunked = try await analyzer.analyze(contentKey: "chunked", chunks: chunks)

        XCTAssertEqual(chunked.algorithmVersion, TrackAnalysisAlgorithm.version)
        XCTAssertEqual(chunked.duration, whole.duration)
        XCTAssertEqual(chunked.sampleRate, whole.sampleRate)
        XCTAssertEqual(chunked.tempo, whole.tempo)
        XCTAssertEqual(chunked.key, whole.key)
        XCTAssertEqual(chunked.energy, whole.energy)
        XCTAssertEqual(chunked.cuePoints, whole.cuePoints)
    }

    func testStreamingEngineHandlesLongTrackIncrementallyWithBoundedKeyBuffer() throws {
        let oneSecond = makeClickAudio(bpm: 120, duration: 1, offset: 0.25)
        var engine = try StreamingAnalysisEngine(sampleRate: sampleRate)
        let seconds = 9 * 60
        for _ in 0..<seconds {
            try engine.append(samples: oneSecond[...])
            XCTAssertLessThanOrEqual(engine.retainedKeyFrameCount, 256)
        }
        let analysis = try engine.finish(contentKey: "long-stream")

        XCTAssertEqual(analysis.duration, TimeInterval(seconds), accuracy: 1e-9)
        XCTAssertEqual(analysis.sampleRate, sampleRate)
        XCTAssertEqual(analysis.tempo.bpm, 120, accuracy: 1)
        XCTAssertGreaterThan(analysis.tempo.confidence, 0.5)
        XCTAssertGreaterThan(analysis.key.confidence, 0.3)
        XCTAssertEqual(analysis.energy.samples.count, seconds * 4)
        XCTAssertLessThanOrEqual(engine.retainedKeyFrameCount, 256)
    }
}
