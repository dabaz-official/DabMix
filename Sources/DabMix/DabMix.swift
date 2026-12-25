import Foundation

/// Package-level metadata for DabMix.
///
/// Dual-deck crossfade playback is provided by ``DabMixPlayer``; track
/// analysis and AutoMix planning are later milestones. Host queue policy,
/// catalog access, persistence, lyrics, and UI stay outside this package.
public enum DabMix {
    /// Semantic version of the package's current contract.
    public static let version = "0.2.0"
}
