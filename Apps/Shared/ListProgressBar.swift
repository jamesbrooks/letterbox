import SwiftUI

/// A thin bar under the list header that fills as the list loads, then fades.
struct ListProgressBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let progress: Double?
    let accent: Color

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                accent.opacity(0.15)
                accent.frame(width: geometry.size.width * min(max(progress ?? 1, 0.04), 1))
            }
        }
        .frame(height: 2)
        .opacity(progress == nil ? 0 : 1)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: progress)
        .accessibilityElement()
        .accessibilityLabel("Loading")
        .accessibilityValue(progress.map { $0.formatted(.percent.precision(.fractionLength(0))) } ?? "")
        .accessibilityHidden(progress == nil)
    }
}
