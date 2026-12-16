import Foundation

/**
 * The arithmetic behind the player's timeline: how long a song really is, and
 * where its end is.
 *
 * AVPlayer is not reliable about duration for the streams OpenMusic plays.
 * An HLS or HE-AAC/SBR stream can report twice the song's length (its sample
 * rate is halved in the container) or `.indefinite` for a stream that never
 * ends. Left alone, the progress bar runs past the end of the song and the
 * player sits in trailing silence, never calling the end-of-song handler.
 * These functions resolve a finite length from what the stream says and what
 * the song's own metadata says, so both the player and its tests agree.
 */
public enum PlaybackTimeline {
    /**
     * How long the song is: the stream's own duration when that's believable,
     * otherwise the authoritative length. A reported length more than two
     * seconds past the authoritative one is an inflated container (a doubled
     * HE-AAC rate, a playlist padded with silence), not a longer song, and is
     * clamped to the real length. [expected] should be the most trustworthy
     * length available: the source's own duration, else the metadata's.
     */
    public static func resolveDuration(reported: Double?, expected: Double?) -> Double {
        let expectedValue = confident(expected)
        let reportedValue = confident(reported)
        guard let reportedValue else { return expectedValue ?? 0 }
        guard let expectedValue else { return reportedValue }
        if reportedValue - expectedValue > 2 { return expectedValue }
        return reportedValue
    }

    /**
     * The length of a media playlist, adding up its `#EXTINF` segments; nil
     * when it doesn't say. This is the authoritative length for an HLS stream
     * whose container reports `.indefinite` or a doubled rate.
     */
    public static func hlsDuration(_ media: String) -> Double? {
        var total = 0.0
        var found = false
        for line in media.split(whereSeparator: \.isNewline) where line.hasPrefix("#EXTINF:") {
            let value = line.dropFirst("#EXTINF:".count).split(separator: ",").first ?? ""
            guard let seconds = Double(String(value).trimmingCharacters(in: .whitespaces)), seconds.isFinite, seconds > 0 else { continue }
            total += seconds
            found = true
        }
        return found && total > 0 ? total : nil
    }

    /** [position] held inside the song: never before its start or past its end. */
    public static func clamp(_ position: Double, duration: Double) -> Double {
        guard position.isFinite else { return 0 }
        let pastZero = max(0, position)
        guard duration.isFinite, duration > 0 else { return pastZero }
        return min(pastZero, duration)
    }

    /** Whether [position] has reached the song's end, within [tolerance] seconds. */
    public static func reachedEnd(_ position: Double, duration: Double, tolerance: Double = 0.25) -> Bool {
        guard duration.isFinite, duration > 0, position.isFinite else { return false }
        return position >= duration - tolerance
    }

    /** A positive, finite number of seconds, or nil for "no idea". */
    private static func confident(_ value: Double?) -> Double? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return value
    }
}
