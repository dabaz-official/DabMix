import DabPlayer
import Foundation

/// Configuration for a `DabMixPlayer`.
public struct DabMixConfiguration: Sendable, Equatable {
    /// Crossfade duration is expressed in whole seconds inside this range.
    public static let crossfadeSecondsRange = 1...12
    /// Default crossfade duration used when none is supplied.
    public static let defaultCrossfadeSeconds = 6

    private var crossfadeSecondsStorage: Int

    /// Crossfade duration in whole seconds, clamped to `1...12`.
    public var crossfadeSeconds: Int {
        get { crossfadeSecondsStorage }
        set { crossfadeSecondsStorage = Self.clampCrossfadeSeconds(newValue) }
    }

    /// Configuration forwarded to each underlying `DabPlayer` deck.
    public var player: DabPlayerConfiguration

    /// Creates a configuration. Out-of-range crossfade durations are clamped.
    public init(
        crossfadeSeconds: Int = DabMixConfiguration.defaultCrossfadeSeconds,
        player: DabPlayerConfiguration = DabPlayerConfiguration()
    ) {
        self.crossfadeSecondsStorage = Self.clampCrossfadeSeconds(crossfadeSeconds)
        self.player = player
    }

    /// Clamps a requested crossfade duration to the supported range.
    public static func clampCrossfadeSeconds(_ seconds: Int) -> Int {
        min(max(seconds, crossfadeSecondsRange.lowerBound), crossfadeSecondsRange.upperBound)
    }
}

/// Namespace for the equal-power crossfade gain curve.
///
/// The outgoing curve is `cos(p * pi/2)` and the incoming curve is
/// `sin(p * pi/2)`: the sum of squared gains stays at one through the fade.
public enum CrossfadeCurve {
    /// Returns the outgoing and incoming gains for a normalized progress in
    /// `0...1`. Values outside that range are clamped.
    public static func gains(progress: Double) -> (outgoing: Float, incoming: Float) {
        guard progress.isFinite else { return (1, 0) }
        let clamped = min(max(progress, 0), 1)
        if clamped <= 0 { return (1, 0) }
        if clamped >= 1 { return (0, 1) }
        let angle = clamped * Double.pi / 2
        return (Float(cos(angle)), Float(sin(angle)))
    }
}

/// Builds the per-frame gain envelopes DabPlayer applies in its render
/// callback. One breakpoint every few hundred frames keeps the equal-power
/// curve within a tiny error while avoiding huge point arrays for 12-second
/// fades.
enum CrossfadeEnvelope {
    static func incoming(
        fadeFrames: Int64,
        maxPoints: Int = 1_024
    ) -> DeckGainEnvelope {
        let frames = max(1, fadeFrames)
        let points = offsets(fadeFrames: frames, maxPoints: maxPoints).map { offset in
            let gain = CrossfadeCurve.gains(
                progress: Double(offset) / Double(frames)
            ).incoming
            return DeckGainPoint(frame: offset, gain: gain)
        }
        return DeckGainEnvelope(points: points)
    }

    static func outgoing(
        startFrame: Int64,
        fadeFrames: Int64,
        maxPoints: Int = 1_024
    ) -> DeckGainEnvelope {
        let frames = max(1, fadeFrames)
        let points = offsets(fadeFrames: frames, maxPoints: maxPoints).map { offset in
            let gain = CrossfadeCurve.gains(
                progress: Double(offset) / Double(frames)
            ).outgoing
            return DeckGainPoint(frame: startFrame + offset, gain: gain)
        }
        return DeckGainEnvelope(points: points)
    }

    private static func offsets(fadeFrames: Int64, maxPoints: Int) -> [Int64] {
        let interval = max(1, fadeFrames / Int64(max(2, maxPoints)))
        var result: [Int64] = []
        var frame: Int64 = 0
        while frame < fadeFrames {
            result.append(frame)
            frame += interval
        }
        result.append(fadeFrames)
        return result
    }
}

/// When an automatic crossfade begins and how long it runs.
public struct CrossfadeSchedule: Equatable, Sendable {
    /// Position on the active track's timeline at which the fade starts.
    public let startTime: TimeInterval
    /// Length of the fade in seconds.
    public let fadeDuration: TimeInterval

    /// Builds a crossfade schedule for the active track.
    ///
    /// A crossfade is scheduled so the fade ends exactly with the track:
    /// `startTime = duration - crossfadeSeconds`. Very short tracks (not
    /// longer than the requested fade), unknown durations, and non-seekable
    /// streams return nil and fall back to a gapless handoff at track end.
    ///
    /// If the active track is already past the normal start time (for example,
    /// the next entry became ready late), the fade is shortened to the time
    /// remaining.
    public static func make(
        duration: TimeInterval,
        currentTime: TimeInterval = 0,
        crossfadeSeconds: Int = DabMixConfiguration.defaultCrossfadeSeconds,
        isSeekable: Bool = true
    ) -> CrossfadeSchedule? {
        guard isSeekable, duration.isFinite, duration > 0 else { return nil }
        let requested = TimeInterval(DabMixConfiguration.clampCrossfadeSeconds(crossfadeSeconds))
        guard duration > requested else { return nil }

        let start = duration - requested
        let now = currentTime.isFinite ? min(max(currentTime, 0), duration) : 0
        let remaining = duration - now
        guard remaining > 0 else { return nil }

        if now < start {
            return CrossfadeSchedule(startTime: start, fadeDuration: requested)
        }
        return CrossfadeSchedule(startTime: now, fadeDuration: min(requested, remaining))
    }
}
