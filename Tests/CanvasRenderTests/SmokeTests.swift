import CaptureCore
import Testing
@testable import CanvasRender

@Test func canvasRenderLoads() {
    #expect(CanvasRenderModule.defaultSnapGranularity == SnapGranularity.window)
}
