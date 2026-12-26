import Foundation

/// Package-level metadata for DabMix.
///
/// Dual-deck crossfade playback is provided by ``DabMixPlayer``; bounded
/// analysis, AutoMix/beat-match planning, and transition diagnostics are also
/// part of the package. Host queue policy, catalog access, persistence, lyrics,
/// and UI stay outside this package.
public enum DabMix {
    /// Semantic version of the package's current contract.
    public static let version = "0.9.0"
}
