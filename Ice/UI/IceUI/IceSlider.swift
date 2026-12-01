//
//  IceSlider.swift
//  Ice
//

import SwiftUI

extension CGFloat {
    /// The minimum height of an ``IceSlider``.
    static let compactSliderMinHeight: CGFloat = 24
}

/// A compact slider that displays its value label inside the track.
///
/// This replaces the `CompactSlider` package, which no longer builds with
/// recent versions of the macOS SDK.
struct IceSlider<Value: BinaryFloatingPoint, ValueLabel: View, ValueLabelSelectability: TextSelectability>: View {
    private let value: Binding<Value>
    private let bounds: ClosedRange<Value>
    private let step: Value
    private let valueLabel: ValueLabel
    private let valueLabelSelectability: ValueLabelSelectability

    @State private var isHovering = false
    @State private var isDragging = false

    init(
        value: Binding<Value>,
        in bounds: ClosedRange<Value> = 0...1,
        step: Value = 0,
        valueLabelSelectability: ValueLabelSelectability = .disabled,
        @ViewBuilder valueLabel: () -> ValueLabel
    ) {
        self.value = value
        self.bounds = bounds
        self.step = step
        self.valueLabel = valueLabel()
        self.valueLabelSelectability = valueLabelSelectability
    }

    init(
        _ valueLabelKey: LocalizedStringKey,
        valueLabelSelectability: ValueLabelSelectability = .disabled,
        value: Binding<Value>,
        in bounds: ClosedRange<Value> = 0...1,
        step: Value = 0
    ) where ValueLabel == Text {
        self.init(
            value: value,
            in: bounds,
            step: step,
            valueLabelSelectability: valueLabelSelectability
        ) {
            Text(valueLabelKey)
        }
    }

    /// The current progress of the slider, in the range `0...1`.
    private var progress: CGFloat {
        let range = bounds.upperBound - bounds.lowerBound
        guard range > 0 else {
            return 0
        }
        let clamped = min(max(value.wrappedValue, bounds.lowerBound), bounds.upperBound)
        return CGFloat((clamped - bounds.lowerBound) / range)
    }

    private var isFocused: Bool {
        isHovering || isDragging
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Color.primary.opacity(0.075))

                Rectangle()
                    .fill(Color.accentColor.opacity(isFocused ? 0.25 : 0.15))
                    .frame(width: proxy.size.width * progress)

                if isFocused {
                    Rectangle()
                        .fill(Color.accentColor)
                        .frame(width: 1)
                        .offset(x: max(0, proxy.size.width * progress - 1))
                }

                valueLabel
                    .textSelection(valueLabelSelectability)
                    .foregroundStyle(Color.primary.opacity(isFocused ? 1 : 0.7))
                    .padding(.horizontal, 6)
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .allowsHitTesting(false)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { gesture in
                        isDragging = true
                        update(locationX: gesture.location.x, width: proxy.size.width)
                    }
                    .onEnded { _ in
                        isDragging = false
                    }
            )
        }
        .frame(minHeight: .compactSliderMinHeight)
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .onHover { hovering in
            isHovering = hovering
        }
    }

    /// Updates the slider's value for the given horizontal location.
    private func update(locationX: CGFloat, width: CGFloat) {
        guard width > 0 else {
            return
        }
        let fraction = Value(min(max(locationX / width, 0), 1))
        var newValue = bounds.lowerBound + fraction * (bounds.upperBound - bounds.lowerBound)
        if step > 0 {
            newValue = bounds.lowerBound + ((newValue - bounds.lowerBound) / step).rounded() * step
        }
        newValue = min(max(newValue, bounds.lowerBound), bounds.upperBound)
        if newValue != value.wrappedValue {
            value.wrappedValue = newValue
        }
    }
}
