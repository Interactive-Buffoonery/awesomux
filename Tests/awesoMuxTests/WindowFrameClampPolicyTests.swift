import CoreGraphics
import Testing
@testable import awesoMux

struct WindowFrameClampPolicyTests {
    @Test
    func placementUsesPrimaryScreenTopBeforeAndAfterUndocking() {
        let laptop = (
            frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            visibleFrame: CGRect(x: 0, y: 50, width: 1440, height: 825)
        )
        let external = (
            frame: CGRect(x: -2560, y: 300, width: 2560, height: 1440),
            visibleFrame: CGRect(x: -2560, y: 300, width: 2560, height: 1415)
        )
        let saved = CGRect(x: -1980, y: 410, width: 1630, height: 960)
        let minimum = CGSize(width: 720, height: 640)
        let docked = WindowFrameClampPolicy.placementFrame(
            for: saved, screens: [laptop, external], fallbackVisibleFrame: laptop.visibleFrame, minSize: minimum
        )
        #expect(docked == CGRect(x: -1980, y: -470, width: 1630, height: 960))

        let undocked = WindowFrameClampPolicy.placementFrame(
            for: saved, screens: [laptop], fallbackVisibleFrame: laptop.visibleFrame, minSize: minimum
        )
        #expect(undocked == CGRect(x: 0, y: 25, width: 1440, height: 825))
    }
}
