import XCTest

final class NarrationProgressTests: XCTestCase {
    private let start = ContinuousClock.now

    private func after(_ seconds: Int) -> ContinuousClock.Instant {
        start.advanced(by: .seconds(seconds))
    }

    func testAShortMessageStartsOverFromTheTop() {
        let progress = NarrationProgress()
        XCTAssertEqual(progress.begin(), .init(block: 0, isRepeat: false))
        progress.reached(0, at: after(0))
        progress.reached(3, at: after(100))
        progress.end(at: after(119))
        XCTAssertEqual(progress.begin(), .init(block: 0, isRepeat: true))
    }

    func testALongDocumentStartsOverFromTheCurrentParagraph() {
        let progress = NarrationProgress()
        _ = progress.begin()
        progress.reached(0, at: after(0))
        progress.reached(9, at: after(115))
        // Two minutes passed inside the paragraph, not before it.
        progress.end(at: after(130))
        XCTAssertEqual(progress.begin(), .init(block: 9, isRepeat: true))

        // The next repeat is measured from there, and an attempt that was cut
        // off before anything was heard loses no ground.
        progress.end(at: after(140))
        XCTAssertEqual(progress.begin(), .init(block: 9, isRepeat: true))
        progress.reached(9, at: after(200))
        progress.reached(11, at: after(260))
        progress.end(at: after(300))
        XCTAssertEqual(progress.begin(), .init(block: 9, isRepeat: true))
    }

    func testOnlyTheTimeBesidesPausesWasHeard() {
        for (heardBefore, block) in [(100, 0), (115, 1)] {
            let progress = NarrationProgress()
            _ = progress.begin()
            progress.reached(0, at: after(0))
            progress.reached(1, at: after(20))
            progress.pause(at: after(heardBefore))
            XCTAssertTrue(progress.resume(at: after(600)))
            progress.end(at: after(610))
            XCTAssertEqual(progress.begin(), .init(block: block, isRepeat: true))
        }
    }

    func testAPausedNarrationCannotBeResumedIntoADictation() {
        let progress = NarrationProgress()
        _ = progress.begin()
        progress.pause()
        XCTAssertTrue(progress.microphoneOpened(), "it is silent and can stay where it is")
        XCTAssertFalse(progress.resume())
        XCTAssertTrue(progress.isPaused)
        progress.microphoneClosed()
        XCTAssertTrue(progress.resume())
        XCTAssertFalse(progress.microphoneOpened(), "it is audible again and must stop")
    }

    func testThePauseAnnouncementStopsForADictation() async {
        for isLate in [false, true] {
            let progress = NarrationProgress()
            _ = progress.begin()
            progress.pause()
            let announcement = Task { () -> Void in
                while !Task.isCancelled { await Task.yield() }
            }
            if isLate { _ = progress.microphoneOpened() }
            progress.announcePause(announcement)
            if !isLate { _ = progress.microphoneOpened() }
            await announcement.value
        }
    }

    func testStartingOverClearsThePause() {
        let progress = NarrationProgress()
        _ = progress.begin()
        progress.pause()
        XCTAssertTrue(progress.isPaused)
        _ = progress.begin()
        XCTAssertFalse(progress.isPaused)
    }
}
