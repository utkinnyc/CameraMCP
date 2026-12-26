import CoreVideo

// The macOS peer fixture generates its own frames. Mirror only the iOS package's
// frame handoff so the real WebRTC encoder receives those buffers directly.
public protocol CameraFrameSink: AnyObject {
    func push(_ buffer: CVPixelBuffer)
}

@MainActor
public final class FrameTap {
    private var sink: (any CameraFrameSink)?

    public init() {}
    public func setFrameSink(_ sink: (any CameraFrameSink)?) { self.sink = sink }
    public func inject(_ buffer: CVPixelBuffer) { sink?.push(buffer) }
}
