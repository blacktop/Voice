import XCTest

@testable import VoiceAudio

final class BuiltInMicrophoneTests: XCTestCase {
    private let airPods = DefaultAudioInputDescription(name: "AirPods", isBluetooth: true)
    private let interface = DefaultAudioInputDescription(name: "Interface", isBluetooth: false)

    func testItStandsInForABluetoothMicrophone() {
        XCTAssertEqual(BuiltInMicrophone.standIn(for: airPods, isLidClosed: false, device: 77), 77)
    }

    func testTheDefaultInputIsUsedOtherwise() {
        XCTAssertNil(BuiltInMicrophone.standIn(for: interface, isLidClosed: false, device: 77))
        XCTAssertNil(BuiltInMicrophone.standIn(for: nil, isLidClosed: false, device: 77))
        XCTAssertNil(BuiltInMicrophone.standIn(for: airPods, isLidClosed: true, device: 77))
        XCTAssertNil(BuiltInMicrophone.standIn(for: airPods, isLidClosed: false, device: nil))
    }
}
