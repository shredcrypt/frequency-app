import CoreGraphics
import XCTest

final class StreamPlaybackPolicyTests: XCTestCase {
    func testLeaveTabKeepsPlayingWhenActive() {
        let action = StreamPlaybackPolicy.leaveTabAction(hasPlayer: true,
                                                         asleep: false,
                                                         paused: false,
                                                         failed: false,
                                                         ended: false,
                                                         inMiniPlayer: false)
        XCTAssertEqual(action, .keepPlayingInBackground)
    }

    func testLeaveTabKeepsMiniPlayerAliveEvenWhenPausedOrEnded() {
        for paused in [false, true] {
            for ended in [false, true] {
                let action = StreamPlaybackPolicy.leaveTabAction(hasPlayer: true,
                                                                 asleep: false,
                                                                 paused: paused,
                                                                 failed: false,
                                                                 ended: ended,
                                                                 inMiniPlayer: true)
                XCTAssertEqual(action, .keepInMiniPlayer)
            }
        }
    }

    func testLeaveTabSuspendsWhenPausedAsleepFailedEndedOrNoPlayer() {
        XCTAssertEqual(StreamPlaybackPolicy.leaveTabAction(hasPlayer: false, asleep: false, paused: false, failed: false, ended: false, inMiniPlayer: false), .suspend)
        XCTAssertEqual(StreamPlaybackPolicy.leaveTabAction(hasPlayer: true, asleep: true, paused: false, failed: false, ended: false, inMiniPlayer: false), .suspend)
        XCTAssertEqual(StreamPlaybackPolicy.leaveTabAction(hasPlayer: true, asleep: false, paused: true, failed: false, ended: false, inMiniPlayer: false), .suspend)
        XCTAssertEqual(StreamPlaybackPolicy.leaveTabAction(hasPlayer: true, asleep: false, paused: false, failed: true, ended: false, inMiniPlayer: false), .suspend)
        XCTAssertEqual(StreamPlaybackPolicy.leaveTabAction(hasPlayer: true, asleep: false, paused: false, failed: false, ended: true, inMiniPlayer: false), .suspend)
    }

    func testCanEnterMiniPlayer() {
        XCTAssertTrue(StreamPlaybackPolicy.canEnterMiniPlayer(hasPlayer: true, asleep: false, failed: false))
        XCTAssertFalse(StreamPlaybackPolicy.canEnterMiniPlayer(hasPlayer: false, asleep: false, failed: false))
        XCTAssertFalse(StreamPlaybackPolicy.canEnterMiniPlayer(hasPlayer: true, asleep: true, failed: false))
        XCTAssertFalse(StreamPlaybackPolicy.canEnterMiniPlayer(hasPlayer: true, asleep: false, failed: true))
    }

    func testNormalizedAspectRatio() {
        XCTAssertEqual(StreamPlaybackPolicy.normalizedAspectRatio(width: 0, height: 0), 16.0 / 9.0, accuracy: 0.001)
        XCTAssertEqual(StreamPlaybackPolicy.normalizedAspectRatio(width: 1920, height: 1080), 16.0 / 9.0, accuracy: 0.001)
        XCTAssertEqual(StreamPlaybackPolicy.normalizedAspectRatio(width: 2560, height: 1080), 2.37, accuracy: 0.01)
        XCTAssertEqual(StreamPlaybackPolicy.normalizedAspectRatio(width: 100, height: 1000), StreamPlaybackPolicy.minAspect, accuracy: 0.001)
        XCTAssertEqual(StreamPlaybackPolicy.normalizedAspectRatio(width: 5000, height: 500), StreamPlaybackPolicy.maxAspect, accuracy: 0.001)
    }

    func testMiniPlayerDefaultFrameSitsInBottomRight() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let frame = StreamPlaybackPolicy.miniPlayerInitialFrame(saved: nil, videoAspect: 16.0 / 9.0, visibleFrame: visible)
        XCTAssertEqual(frame.width, 420, accuracy: 1)
        XCTAssertEqual(frame.height, 236, accuracy: 1)
        XCTAssertEqual(frame.maxX, visible.maxX - StreamPlaybackPolicy.screenMargin, accuracy: 1)
        XCTAssertEqual(frame.minY, visible.minY + StreamPlaybackPolicy.screenMargin, accuracy: 1)
    }

    func testMiniPlayerSavedFrameClampsToVisibleScreenAndAspect() {
        let visible = CGRect(x: 0, y: 0, width: 1280, height: 720)
        let offscreen = CGRect(x: 5000, y: -400, width: 500, height: 280)
        let frame = StreamPlaybackPolicy.miniPlayerInitialFrame(saved: offscreen, videoAspect: 2.0, visibleFrame: visible)
        XCTAssertEqual(frame.width, 500, accuracy: 1)
        XCTAssertEqual(frame.height, 250, accuracy: 1)
        XCTAssertLessThanOrEqual(frame.maxX, visible.maxX)
        XCTAssertGreaterThanOrEqual(frame.minY, visible.minY)
    }

    func testMiniPlayerFrameClampsTooSmallAndTooLarge() {
        let visible = CGRect(x: 0, y: 0, width: 800, height: 600)
        let tiny = StreamPlaybackPolicy.miniPlayerInitialFrame(saved: CGRect(x: 20, y: 20, width: 210, height: 120),
                                                               videoAspect: 16.0 / 9.0,
                                                               visibleFrame: visible)
        XCTAssertEqual(tiny.width, StreamPlaybackPolicy.minWidth, accuracy: 1)

        let huge = StreamPlaybackPolicy.miniPlayerInitialFrame(saved: CGRect(x: 0, y: 0, width: 2000, height: 1200),
                                                               videoAspect: 16.0 / 9.0,
                                                               visibleFrame: visible)
        XCTAssertLessThanOrEqual(huge.width, visible.width - StreamPlaybackPolicy.screenMargin * 2 + 1)
        XCTAssertLessThanOrEqual(huge.height, visible.height - StreamPlaybackPolicy.screenMargin * 2 + 1)
    }
}
