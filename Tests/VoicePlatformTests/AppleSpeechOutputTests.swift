import XCTest

@testable import VoicePlatform

final class AppleSpeechOutputTests: XCTestCase {
    func testSpeedMapsToUtteranceRateAboveNormal() {
        XCTAssertEqual(AppleSpeechOutput.utteranceRate(speed: 1), AppleSpeechOutput.normalRate)
        // Measured: a rate of about 0.707 reads twice as fast as Voice's 0.52.
        XCTAssertEqual(AppleSpeechOutput.utteranceRate(speed: 2), 0.7067, accuracy: 0.001)
        XCTAssertEqual(AppleSpeechOutput.utteranceRate(speed: 1.5), 0.6133, accuracy: 0.001)
        XCTAssertEqual(AppleSpeechOutput.utteranceRate(speed: 10), 1)
    }
}
