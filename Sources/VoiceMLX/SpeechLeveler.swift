import Foundation

/// Keeps a narration at the loudness it opened with. Qwen3-TTS speaks more
/// quietly as an utterance goes on, about 2.6 dB over 30 seconds, and starts
/// the next one loud again, so a long message fades and jumps.
///
/// Loudness is judged from the speech around each moment, so audio is held
/// back until the next two seconds are known. Each role keeps its own target
/// because roles may be different speakers.
struct SpeechLeveler {
    private struct Frame {
        let power: Float
        let peak: Float
    }

    private static let framesPerSecond = 50.0
    /// Gain moves in a straight line across each block of this many frames.
    private static let blockFrames = 48
    /// Just under two one-second model chunks, so a block never waits for a third.
    private static let reachFrames = 94
    private static let maximumGain: Float = 4
    /// Half a second of speech; less says nothing about the speaker's level.
    private static let minimumSpeechFrames = 24
    private static let quietestSpeech: Float = -50

    private var targets: [SpeechNarrationRole: Float] = [:]
    private var role = SpeechNarrationRole.narrator
    private var frameLength = 0
    private var frames: [Frame] = []
    private var held: [Float] = []
    private var releasedBlocks = 0
    private var gain: Float?

    /// Starts an utterance; anything still held from the last one is dropped.
    mutating func begin(role: SpeechNarrationRole) {
        self.role = role
        frames = []
        held = []
        releasedBlocks = 0
        gain = nil
    }

    /// Takes the utterance's next samples and returns those whose gain is settled.
    mutating func level(_ samples: [Float], sampleRate: Double) -> [Float] {
        frameLength = Int(sampleRate / Self.framesPerSecond)
        held += samples
        var start = (frames.count - releasedBlocks * Self.blockFrames) * frameLength
        while start + frameLength <= held.count {
            let frame = held[start..<start + frameLength]
            frames.append(
                Frame(
                    power: frame.reduce(0) { $0 + $1 * $1 } / Float(frameLength),
                    peak: frame.reduce(0) { max($0, abs($1)) }))
            start += frameLength
        }
        return release(final: false)
    }

    /// Returns the rest of the utterance.
    mutating func finish() -> [Float] {
        release(final: true)
    }

    private mutating func release(final: Bool) -> [Float] {
        let blockLength = Self.blockFrames * frameLength
        var output: [Float] = []
        while output.count < held.count {
            let end = (releasedBlocks + 1) * Self.blockFrames
            guard final || frames.count >= end + Self.reachFrames else { break }
            let first = gain ?? amplitude(at: end - Self.blockFrames, after: 1)
            let last = amplitude(at: end, after: first)
            let block = held[output.count..<min(output.count + blockLength, held.count)]
            let step = (last - first) / Float(blockLength)
            output += block.enumerated().map { $1 * (first + step * Float($0)) }
            gain = last
            releasedBlocks += 1
        }
        held.removeFirst(output.count)
        return output
    }

    /// The gain at a frame position, or `previous` where there is too little speech to judge.
    private mutating func amplitude(at position: Int, after previous: Float) -> Float {
        let window = frames[range(around: position, reach: Self.reachFrames)]
        guard let level = Self.speechLevel(window) else { return previous }
        if targets[role] == nil, window.count == 2 * Self.reachFrames { targets[role] = level }
        guard let target = targets[role] else { return 1 }
        let change = min(max(target - level, -Self.maximumGain), Self.maximumGain)
        let peak = frames[range(around: position, reach: Self.blockFrames)].map(\.peak).max() ?? 0
        return min(pow(10, change / 20), max(1, 1 / peak))
    }

    private func range(around position: Int, reach: Int) -> Range<Int> {
        min(max(0, position - reach), frames.count)..<min(position + reach, frames.count)
    }

    /// Mean level in dB of the frames that carry speech: those within 25 dB of the loud ones.
    private static func speechLevel(_ frames: ArraySlice<Frame>) -> Float? {
        guard !frames.isEmpty else { return nil }
        let powers = frames.map(\.power).sorted()
        let floor = powers[(powers.count - 1) * 95 / 100] * pow(10, -2.5)
        let speech = powers.filter { $0 > floor }
        guard speech.count >= minimumSpeechFrames else { return nil }
        let level = 10 * log10(speech.reduce(0, +) / Float(speech.count))
        return level > quietestSpeech ? level : nil
    }
}
