import AVFAudio
import XCTest

@testable import VoiceAudio

final class CaptureConverterTests: XCTestCase {
    /// AirPods can leave 48 kHz for 24 kHz in the middle of a dictation. Another device may
    /// use the output format itself. Each second has a pitch of its own, so audio that is
    /// lost, repeated, out of order or at the wrong speed shows.
    func testNothingIsLostWhenTheMicrophoneChangesFormat() throws {
        let converter = CaptureConverter(to: try format(rate: 16_000))
        var output: [AVAudioPCMBuffer] = []
        let seconds = [(48_000.0, 100.0), (24_000, 200), (16_000, 300), (48_000, 400)]
        for (rate, pitch) in seconds {
            for tenth in 0..<10 {
                output += try converter.convert(
                    try tone(pitch, rate: rate, from: Double(tenth) / 10, seconds: 0.1))
            }
        }
        output += try converter.finish()

        let samples = output.flatMap(samples(of:))
        XCTAssertEqual(samples.count, 64_000, accuracy: 4)
        for (second, (_, pitch)) in seconds.enumerated() {
            let part = samples.dropFirst(second * 16_000).prefix(16_000)
            let crossings = zip(part, part.dropFirst()).count { ($0 < 0) != ($1 < 0) }
            XCTAssertEqual(Double(crossings), pitch * 2, accuracy: 4, "second \(second)")
        }
    }

    func testBuffersOfAnyLengthAreConvertedInFull() throws {
        for (rate, frames) in [(48_000.0, 1_024), (48_000, 19_200), (16_000, 6_400)] {
            let converter = CaptureConverter(to: try format(rate: 16_000))
            let length = Double(frames) / rate
            var count = 0
            for index in 0..<10 {
                let input = try tone(100, rate: rate, from: Double(index) * length, seconds: length)
                count += try converter.convert(input).reduce(0) { $0 + Int($1.frameLength) }
            }
            count += try converter.finish().reduce(0) { $0 + Int($1.frameLength) }
            XCTAssertEqual(Double(count), length * 160_000, accuracy: 4, "\(frames) at \(rate)")
        }
    }

    private func format(rate: Double) throws -> AVAudioFormat {
        try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
    }

    private func tone(
        _ pitch: Double, rate: Double, from start: Double, seconds: Double
    ) throws -> AVAudioPCMBuffer {
        let frames = AVAudioFrameCount((rate * seconds).rounded())
        let buffer = try XCTUnwrap(
            AVAudioPCMBuffer(pcmFormat: try format(rate: rate), frameCapacity: frames))
        buffer.frameLength = frames
        let data = try XCTUnwrap(buffer.floatChannelData?.pointee)
        for frame in 0..<Int(frames) {
            data[frame] = Float(sin(2 * .pi * pitch * (start + Double(frame) / rate)))
        }
        return buffer
    }

    private func samples(of buffer: AVAudioPCMBuffer) -> [Float] {
        guard let data = buffer.floatChannelData?.pointee else { return [] }
        return Array(UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)))
    }
}
