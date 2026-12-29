import AVFAudio
import Foundation
import Synchronization
import VoiceAudio
import XCTest

@testable import VoiceMLX

final class MLXAudioCaptureTests: XCTestCase {
    func testAudioHeardBeforeAFailureIsKept() throws {
        let heard = try MLXAudioRecording(onFailure: { _ in })
        heard.append(try buffer(rate: 16_000, seconds: 0.5, level: 0.5))
        heard.fail(MicrophoneError.lost)
        heard.append(try buffer(rate: 16_000, seconds: 0.5, level: 0.5))
        XCTAssertEqual(try heard.audio().duration, 0.5, accuracy: 0.01)

        let heardNothing = try MLXAudioRecording(onFailure: { _ in })
        heardNothing.fail(MicrophoneError.lost)
        XCTAssertThrowsError(try heardNothing.audio()) { error in
            guard case MicrophoneError.lost = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
    }

    /// Each tenth of a second has a level of its own, so the end shows where it was cut.
    func testTheTimeLimitIsExactAndReportedOnce() throws {
        for rate in [16_000.0, 48_000] {
            let failures = Mutex(0)
            let recording = try MLXAudioRecording(
                maximumDuration: 1.05, onFailure: { _ in failures.withLock { $0 += 1 } })
            for tenth in 0..<15 {
                recording.append(
                    try buffer(rate: rate, seconds: 0.1, level: Float(tenth) / 20))
            }

            XCTAssertEqual(failures.withLock { $0 }, 1)
            let samples = try recording.audio().samples
            XCTAssertEqual(samples.count, 16_800)
            XCTAssertEqual(samples.last ?? 0, 0.5, accuracy: 0.05)
        }
    }

    /// The converter holds back the last 10 ms until it is told that nothing follows.
    func testTheEndOfARecordingIsKept() throws {
        let recording = try MLXAudioRecording(onFailure: { _ in })
        for _ in 0..<5 {
            recording.append(try buffer(rate: 48_000, seconds: 0.1, level: 0.5))
        }
        XCTAssertEqual(try recording.audio().duration, 0.5, accuracy: 0.001)
    }

    private func buffer(rate: Double, seconds: Double, level: Float) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(
            AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let frames = AVAudioFrameCount(rate * seconds)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        try XCTUnwrap(buffer.floatChannelData).pointee.update(
            repeating: level, count: Int(frames))
        return buffer
    }
}
