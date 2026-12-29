import AVFAudio
import Foundation
import VoiceAudio

enum MLXAudioFileLoaderError: LocalizedError {
    case unreadable(String)
    case empty(String)
    case conversionFailed(String)

    var errorDescription: String? {
        switch self {
        case .unreadable(let name):
            "Could not read audio file \(name)."
        case .empty(let name):
            "Audio file \(name) contains no samples."
        case .conversionFailed(let name):
            "Could not convert \(name) to 16 kHz mono for the ASR models."
        }
    }
}

/// Reads an audio file (WAV, M4A, MP3, AIFF — anything AVAudioFile decodes)
/// and converts it to the 16 kHz mono Float32 samples the MLX ASR models
/// expect.
enum MLXAudioFileLoader {
    static func load(url: URL, sampleRate: Double = 16_000) throws -> MLXCapturedAudio {
        let name = url.lastPathComponent
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw MLXAudioFileLoaderError.unreadable(name)
        }
        guard file.length > 0,
            let sourceBuffer = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat,
                frameCapacity: AVAudioFrameCount(file.length)
            )
        else {
            throw MLXAudioFileLoaderError.empty(name)
        }
        do {
            try file.read(into: sourceBuffer)
        } catch {
            throw MLXAudioFileLoaderError.unreadable(name)
        }
        guard sourceBuffer.frameLength > 0 else {
            throw MLXAudioFileLoaderError.empty(name)
        }

        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)
        else { throw MLXAudioFileLoaderError.conversionFailed(name) }
        let samples: [Float]
        do {
            let converter = CaptureConverter(to: format)
            let buffers = try converter.convert(sourceBuffer) + converter.finish()
            samples = try buffers.flatMap(MLXAudioRecording.monoSamples(from:))
        } catch {
            throw MLXAudioFileLoaderError.conversionFailed(name)
        }
        guard !samples.isEmpty else {
            throw MLXAudioFileLoaderError.empty(name)
        }
        return MLXCapturedAudio(samples: samples, sampleRate: sampleRate)
    }
}
