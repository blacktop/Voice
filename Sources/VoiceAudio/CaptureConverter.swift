import AVFAudio
import Foundation

/// Converts the audio of one capture to one format, also when the microphone changes
/// format on the way.
public final class CaptureConverter {
    enum ConversionError: LocalizedError {
        case unsupportedFormat(AVAudioFormat)
        case failed(AVAudioFormat)

        var errorDescription: String? {
            switch self {
            case .unsupportedFormat(let format):
                "Voice cannot convert the audio of this microphone (\(format))."
            case .failed(let format):
                "Converting the audio of this microphone failed (\(format))."
            }
        }
    }

    private let outputFormat: AVAudioFormat
    private var converter: AVAudioConverter?

    public init(to outputFormat: AVAudioFormat) { self.outputFormat = outputFormat }

    public func convert(_ buffer: AVAudioPCMBuffer) throws -> [AVAudioPCMBuffer] {
        var output: [AVAudioPCMBuffer] = []
        if converter?.inputFormat != buffer.format {
            output = try finish()
            converter = AVAudioConverter(from: buffer.format, to: outputFormat)
        }
        guard let converter else { throw ConversionError.unsupportedFormat(buffer.format) }
        let ratio = outputFormat.sampleRate / buffer.format.sampleRate
        let frames = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        return try output + run(converter, on: Input(buffer), frames: frames)
    }

    /// The end of the audio. A converter holds back about 10 ms until it is told that
    /// nothing follows.
    public func finish() throws -> [AVAudioPCMBuffer] {
        guard let converter = converter.take() else { return [] }
        return try run(converter, on: Input(nil), frames: 4_096)
    }

    private func run(
        _ converter: AVAudioConverter, on input: Input, frames: AVAudioFrameCount
    ) throws -> [AVAudioPCMBuffer] {
        var buffers: [AVAudioPCMBuffer] = []
        while true {
            guard let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: frames)
            else { throw ConversionError.unsupportedFormat(outputFormat) }
            var failure: NSError?
            let status = converter.convert(to: output, error: &failure) { _, status in
                input.next(status: status)
            }
            if let failure { throw failure }
            guard status != .error else { throw ConversionError.failed(converter.inputFormat) }
            if output.frameLength > 0 { buffers.append(output) }
            guard status == .haveData, output.frameLength > 0 else { return buffers }
        }
    }

    /// Supplies one buffer, or the end of the audio when there is none. The converter asks
    /// for it before `convert` returns, on the same thread.
    private final class Input: @unchecked Sendable {
        private var buffer: AVAudioPCMBuffer?
        private let statusWhenEmpty: AVAudioConverterInputStatus

        init(_ buffer: AVAudioPCMBuffer?) {
            self.buffer = buffer
            statusWhenEmpty = buffer == nil ? .endOfStream : .noDataNow
        }

        func next(status: UnsafeMutablePointer<AVAudioConverterInputStatus>) -> AVAudioBuffer? {
            defer { buffer = nil }
            status.pointee = buffer == nil ? statusWhenEmpty : .haveData
            return buffer
        }
    }
}
