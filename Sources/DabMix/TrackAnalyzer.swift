import CryptoKit
import DabPlayer
import Foundation

/// Deterministic, cancellable local track analyzer.
///
/// `TrackAnalyzer` accepts host-supplied mono PCM and a caller-defined content
/// key, computes advisory tempo/key/energy features off the main and audio
/// threads, and caches results locally by content key and algorithm version.
/// It never decodes, streams, fetches metadata, or talks to a music service.
/// Analysis is opt-in and never runs automatically on `DabMixPlayer` or on the
/// audio render path.
public actor TrackAnalyzer {
    private let cacheDirectory: URL
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    /// Creates an analyzer with a local cache directory.
    ///
    /// - Parameter cacheDirectory: Directory for derived analysis JSON files.
    ///   `nil` uses `Caches/DabMix/Analysis` under the user caches directory.
    public init(cacheDirectory: URL? = nil) {
        self.cacheDirectory = cacheDirectory ?? Self.defaultCacheDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder
        self.decoder = JSONDecoder()
    }

    /// Returns a cached result for `contentKey` at the current algorithm
    /// version, or `nil` on a cache miss, corrupt file, or stale version.
    public func cachedAnalysis(for contentKey: String) -> TrackAnalysis? {
        loadCachedAnalysis(contentKey: contentKey)
    }

    /// Removes the cached result for `contentKey` at the current algorithm
    /// version. Results from other versions are ignored by cache reads.
    public func removeCachedAnalysis(for contentKey: String) {
        let url = AnalysisCacheNaming.fileURL(
            directory: cacheDirectory,
            contentKey: contentKey,
            algorithmVersion: TrackAnalysisAlgorithm.version
        )
        try? FileManager.default.removeItem(at: url)
    }

    /// Analyzes host-supplied mono PCM for `contentKey`.
    ///
    /// A cache hit for the current algorithm version returns immediately
    /// without inspecting or recomputing `audio`. On a miss, input is validated
    /// and the bounded-memory streaming feature extractors run in a detached
    /// utility task; cooperative cancellation throws `CancellationError`. The
    /// result is cached locally as derived JSON when possible; cache read/write
    /// failures never fail the analysis itself.
    public func analyze(
        contentKey: String,
        audio: AnalysisAudio
    ) async throws -> TrackAnalysis {
        try Task.checkCancellation()
        guard !contentKey.isEmpty else {
            throw TrackAnalysisError(
                code: .emptyContentKey,
                message: "Track analysis requires a non-empty content key"
            )
        }
        if let cached = loadCachedAnalysis(contentKey: contentKey) {
            return cached
        }

        let sampleRate = audio.sampleRate
        let samples = audio.samples
        let work = Task.detached(priority: .utility) {
            try AnalysisEngine.analyze(
                contentKey: contentKey,
                sampleRate: sampleRate,
                samples: samples
            )
        }
        let analysis = try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
        try Task.checkCancellation()
        saveCachedAnalysis(analysis)
        return analysis
    }

    /// Analyzes decoded PCM chunks supplied by a `DabPCMReader`.
    ///
    /// The analyzer takes ownership of the reader for the call: it consumes
    /// chunks in order until EOF or cancels the reader on cache hit, error, or
    /// completion. Chunks must begin at entry media frame `0`, be contiguous,
    /// use one positive finite sample rate, and have equal-length planar
    /// stereo channels when stereo; stereo chunks are downmixed by averaging
    /// left and right. Chunks are processed incrementally with bounded working
    /// memory and are not retained as a complete PCM buffer. Partial readers
    /// (for example a late-attached history window starting after frame `0`)
    /// are rejected with
    /// ``TrackAnalysisError/Code/invalidReaderAudio``; reader failures
    /// (`DabPCMReaderError`) propagate unchanged. Task cancellation cancels
    /// the reader and throws `CancellationError`.
    public func analyze(
        contentKey: String,
        reader: DabPCMReader
    ) async throws -> TrackAnalysis {
        defer { reader.cancel() }
        try Task.checkCancellation()
        guard !contentKey.isEmpty else {
            throw TrackAnalysisError(
                code: .emptyContentKey,
                message: "Track analysis requires a non-empty content key"
            )
        }
        if let cached = loadCachedAnalysis(contentKey: contentKey) {
            return cached
        }
        let work = Task.detached(priority: .utility) {
            var accumulator = AnalysisChunkAccumulator()
            while let chunk = try await reader.nextChunk() {
                try Task.checkCancellation()
                try accumulator.append(chunk)
            }
            try Task.checkCancellation()
            return try accumulator.finish(contentKey: contentKey)
        }
        let analysis = try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
            reader.cancel()
        }
        try Task.checkCancellation()
        saveCachedAnalysis(analysis)
        return analysis
    }

    /// Internal chunk-array entry point used by tests to verify reader chunk
    /// validation without constructing a live reader.
    func analyze(
        contentKey: String,
        chunks: [DabPCMChunk]
    ) async throws -> TrackAnalysis {
        try Task.checkCancellation()
        guard !contentKey.isEmpty else {
            throw TrackAnalysisError(
                code: .emptyContentKey,
                message: "Track analysis requires a non-empty content key"
            )
        }
        if let cached = loadCachedAnalysis(contentKey: contentKey) {
            return cached
        }
        let work = Task.detached(priority: .utility) {
            var accumulator = AnalysisChunkAccumulator()
            for chunk in chunks {
                try Task.checkCancellation()
                try accumulator.append(chunk)
            }
            try Task.checkCancellation()
            return try accumulator.finish(contentKey: contentKey)
        }
        let analysis = try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
        try Task.checkCancellation()
        saveCachedAnalysis(analysis)
        return analysis
    }

    private func loadCachedAnalysis(contentKey: String) -> TrackAnalysis? {
        let url = AnalysisCacheNaming.fileURL(
            directory: cacheDirectory,
            contentKey: contentKey,
            algorithmVersion: TrackAnalysisAlgorithm.version
        )
        guard let data = try? Data(contentsOf: url),
              let analysis = try? decoder.decode(TrackAnalysis.self, from: data),
              analysis.algorithmVersion == TrackAnalysisAlgorithm.version,
              analysis.contentKey == contentKey
        else {
            return nil
        }
        return analysis
    }

    private func saveCachedAnalysis(_ analysis: TrackAnalysis) {
        let url = AnalysisCacheNaming.fileURL(
            directory: cacheDirectory,
            contentKey: analysis.contentKey,
            algorithmVersion: analysis.algorithmVersion
        )
        guard let data = try? encoder.encode(analysis) else { return }
        try? FileManager.default.createDirectory(
            at: cacheDirectory,
            withIntermediateDirectories: true
        )
        try? data.write(to: url, options: .atomic)
    }

    private static func defaultCacheDirectory() -> URL {
        let base = FileManager.default.urls(
            for: .cachesDirectory,
            in: .userDomainMask
        ).first ?? URL(
            fileURLWithPath: NSTemporaryDirectory(),
            isDirectory: true
        )
        return base
            .appendingPathComponent("DabMix", isDirectory: true)
            .appendingPathComponent("Analysis", isDirectory: true)
    }
}

/// Cache file naming shared with tests: the key includes both the caller's
/// content key and the analysis algorithm version.
enum AnalysisCacheNaming {
    static func cacheKey(contentKey: String, algorithmVersion: String) -> String {
        "\(algorithmVersion)\u{0}\(contentKey)"
    }

    static func fileURL(
        directory: URL,
        contentKey: String,
        algorithmVersion: String
    ) -> URL {
        let key = cacheKey(
            contentKey: contentKey,
            algorithmVersion: algorithmVersion
        )
        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent("\(hex).json", isDirectory: false)
    }
}
