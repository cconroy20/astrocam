import SwiftUI
import Combine
import AstroCore

// Values that change on every frame, or many times a second during one, each in a small ObservableObject of its
// own. The model holds them but does not publish them, so a new frame or a tick of the exposure countdown redraws
// only the views that show them, not the window (every view observes the whole CameraModel, and the tab list
// forwards the model's changes to the app's top-level views). A view that shows one of these takes the object too:
// `@ObservedObject var progress: ProgressState`, set in its init from the model (see `ExposureProgressView`).

/// The exposure countdown and download percent.
final class ProgressState: ObservableObject {
    @Published var progress = ExposureProgress()
    @Published var exposureStarted: Date?
}

/// The stream's frame rate and the frames the camera dropped.
final class RateState: ObservableObject {
    @Published var fps: Double?
    @Published var dropped = 0
}

/// The statistics of the frame shown and of the box drawn on it, and the range the histogram plots.
final class StatsState: ObservableObject {
    @Published var stats: Stats?
    @Published var boxStats: Stats?
    @Published var histAxis: (lo: Double, hi: Double)?
}
