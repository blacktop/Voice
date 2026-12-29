import AVFAudio
import XCTest

@testable import VoiceMLX

final class MLXAudioFileLoaderTests: XCTestCase {
    /// A recording from an audio interface can have the voice on any of its channels.
    func testEveryChannelOfAFileIsHeard() throws {
        for channels in [1, 2, 4] {
            for active in 0..<channels {
                let url = FileManager.default.temporaryDirectory
                    .appendingPathComponent("\(UUID().uuidString).wav")
                defer { try? FileManager.default.removeItem(at: url) }
                try write(channels: channels, active: active, to: url)

                let audio = try MLXAudioFileLoader.load(url: url)
                XCTAssertEqual(audio.duration, 0.5, accuracy: 0.01)
                XCTAssertGreaterThan(
                    audio.samples.max() ?? 0, 0.8 / Float(channels),
                    "channel \(active + 1) of \(channels)")
            }
        }
    }

    private func write(channels: Int, active: Int, to url: URL) throws {
        let layout = try XCTUnwrap(
            AVAudioChannelLayout(
                layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels)))
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: true,
            channelLayout: layout)
        let file = try AVAudioFile(
            forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32,
            interleaved: true)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24_000))
        buffer.frameLength = 24_000
        let samples = try XCTUnwrap(buffer.floatChannelData)[0]
        for frame in 0..<24_000 {
            for channel in 0..<channels {
                samples[frame * channels + channel] =
                    channel == active ? sin(Float(frame) * 0.05) : 0
            }
        }
        try file.write(from: buffer)
    }
}
