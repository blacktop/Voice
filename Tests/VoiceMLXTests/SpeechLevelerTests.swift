import Foundation
import XCTest

@testable import VoiceMLX

final class SpeechLevelerTests: XCTestCase {
    func testFadeAndLouderRestartKeepTheOpeningLevel() {
        var leveler = SpeechLeveler()
        let first = level(speech(seconds: 24, from: -20, to: -23.5), with: &leveler)
        let second = level(speech(seconds: 24, from: -17.5, to: -22), with: &leveler)
        XCTAssertEqual(loudness(first.prefix(48_000)), -20, accuracy: 0.5)
        for audio in [first, second] {
            for start in stride(from: 0, to: audio.count, by: 48_000) {
                XCTAssertEqual(loudness(audio[start..<start + 48_000]), -20.3, accuracy: 0.5)
            }
        }
    }

    func testChunkSizesDoNotChangeTheResult() {
        let input = speech(seconds: 12, from: -20, to: -26) + [0.1, 0.1, 0.1]
        var leveler = SpeechLeveler()
        let whole = level(input, with: &leveler, chunk: input.count)
        XCTAssertEqual(whole.count, input.count)
        for chunk in [997, 23_040] {
            var leveler = SpeechLeveler()
            XCTAssertEqual(level(input, with: &leveler, chunk: chunk), whole)
        }
    }

    func testAudioIsReleasedAfterThreeModelChunks() {
        var leveler = SpeechLeveler()
        leveler.begin(role: .narrator)
        // The model's first one-second chunk is 20 ms shorter than the rest.
        let released = [22_560, 23_040, 23_040, 23_040].map {
            leveler.level([Float](repeating: 0.1, count: $0), sampleRate: 24_000).count
        }
        XCTAssertEqual(released, [0, 0, 23_040, 23_040])
        XCTAssertEqual(leveler.finish().count, 45_600)
        leveler.begin(role: .narrator)
        XCTAssertTrue(leveler.finish().isEmpty)
    }

    func testGainIsLimitedAndNeverClips() {
        var leveler = SpeechLeveler()
        _ = level(speech(seconds: 6, from: -10, to: -10), with: &leveler)
        let quiet = level(speech(seconds: 6, from: -30, to: -30), with: &leveler)
        XCTAssertEqual(loudness(quiet[...]), -26, accuracy: 0.1)

        var click = speech(seconds: 6, from: -20, to: -20)
        click[72_000] = 0.99
        XCTAssertLessThanOrEqual(level(click, with: &leveler).map(abs).max() ?? 0, 1)
    }

    func testRoomToneAndTooLittleSpeechAreLeftAlone() {
        var leveler = SpeechLeveler()
        _ = level(speech(seconds: 6, from: -20, to: -20), with: &leveler)
        for input in [
            speech(seconds: 6, from: -55, to: -55), speech(seconds: 0.4, from: -26, to: -26),
            [Float](repeating: 0, count: 48_000),
        ] {
            XCTAssertEqual(level(input, with: &leveler), input)
        }
    }

    func testEachRoleKeepsItsOwnLevel() {
        var leveler = SpeechLeveler()
        let narrator = speech(seconds: 6, from: -20, to: -20)
        let aside = speech(seconds: 6, from: -24, to: -24)
        XCTAssertEqual(loudness(level(narrator, with: &leveler)[...]), -20, accuracy: 0.1)
        XCTAssertEqual(
            loudness(level(aside, with: &leveler, role: .aside)[...]), -24, accuracy: 0.1)
        XCTAssertEqual(loudness(level(aside, with: &leveler)[...]), -20, accuracy: 0.1)
    }

    private func level(
        _ samples: [Float], with leveler: inout SpeechLeveler,
        role: SpeechNarrationRole = .narrator, chunk: Int = 24_000
    ) -> [Float] {
        leveler.begin(role: role)
        var output: [Float] = []
        for start in stride(from: 0, to: samples.count, by: chunk) {
            output += leveler.level(
                Array(samples[start..<min(start + chunk, samples.count)]), sampleRate: 24_000)
        }
        return output + leveler.finish()
    }

    /// A 200 Hz tone whose level moves in a straight line, in dB, between two loudnesses.
    private func speech(seconds: Double, from start: Float, to end: Float) -> [Float] {
        let count = Int(seconds * 24_000)
        return (0..<count).map { index in
            let decibels = start + (end - start) * Float(index) / Float(count)
            return sin(Float(index % 120) / 120 * 2 * .pi) * pow(10, decibels / 20)
                * Float(2).squareRoot()
        }
    }

    private func loudness(_ samples: ArraySlice<Float>) -> Float {
        10 * log10(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count))
    }
}
