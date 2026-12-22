import FastReadCore
import SwiftUI

struct PageNumberStepperField: View {
    let label: String
    @Binding var pageIndex: Int
    let totalPages: Int

    var body: some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField(
                "",
                value: Binding(
                    get: { pageIndex + 1 },
                    set: { newVal in
                        pageIndex = max(0, min(max(0, totalPages - 1), newVal - 1))
                    }
                ),
                format: .number
            )
            .textFieldStyle(.roundedBorder)
            .frame(width: 56)
            .monospacedDigit()
            Stepper(
                "",
                value: Binding(
                    get: { pageIndex },
                    set: { pageIndex = max(0, min(max(0, totalPages - 1), $0)) }
                ),
                in: 0...max(0, totalPages - 1)
            )
            .labelsHidden()
            Text("/ \(max(1, totalPages))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

struct SpreadInteractiveCropOverlay: View {
    let previewImageSize: CGSize
    let leftSourceSize: CGSize
    let rightSourceSize: CGSize
    let gutterPixels: Int
    let scalingMode: SpreadScalingMode
    let alignment: SpreadVerticalAlignment
    @Binding var leftCrop: EdgeInsetsPx
    @Binding var rightCrop: EdgeInsetsPx

    @State private var activeDragStart: (key: String, value: Int, pxPerPt: CGFloat)?

    var body: some View {
        GeometryReader { geo in
            let fitRect = fittedRect(imageSize: previewImageSize, in: geo.size)
            let leftCroppedSize = CGSize(
                width: max(1, leftSourceSize.width - CGFloat(leftCrop.left + leftCrop.right)),
                height: max(1, leftSourceSize.height - CGFloat(leftCrop.top + leftCrop.bottom))
            )
            let rightCroppedSize = CGSize(
                width: max(1, rightSourceSize.width - CGFloat(rightCrop.left + rightCrop.right)),
                height: max(1, rightSourceSize.height - CGFloat(rightCrop.top + rightCrop.bottom))
            )
            let opts = SpreadCompositionOptions(gutterPixels: gutterPixels, scalingMode: scalingMode, alignment: alignment)
            let layout = SpreadCompositor.computeLayout(leftSize: leftCroppedSize, rightSize: rightCroppedSize, options: opts)
            let scaleX = fitRect.width / max(1, CGFloat(layout.canvasWidth))
            let scaleY = fitRect.height / max(1, CGFloat(layout.canvasHeight))
            // CoreGraphics origins are bottom-left; SwiftUI positions are top-left.
            let leftRect = CGRect(
                x: fitRect.minX + layout.leftOrigin.x * scaleX,
                y: fitRect.minY + (CGFloat(layout.canvasHeight) - layout.leftOrigin.y - layout.leftDrawSize.height) * scaleY,
                width: max(1, layout.leftDrawSize.width * scaleX),
                height: max(1, layout.leftDrawSize.height * scaleY)
            )
            let rightRect = CGRect(
                x: fitRect.minX + layout.rightOrigin.x * scaleX,
                y: fitRect.minY + (CGFloat(layout.canvasHeight) - layout.rightOrigin.y - layout.rightDrawSize.height) * scaleY,
                width: max(1, layout.rightDrawSize.width * scaleX),
                height: max(1, layout.rightDrawSize.height * scaleY)
            )

            ZStack {
                pageCropHandles(
                    sideKey: "L",
                    rect: leftRect,
                    sourceSize: leftSourceSize,
                    croppedSize: leftCroppedSize,
                    crop: $leftCrop
                )

                pageCropHandles(
                    sideKey: "R",
                    rect: rightRect,
                    sourceSize: rightSourceSize,
                    croppedSize: rightCroppedSize,
                    crop: $rightCrop
                )
            }
        }
    }

    private func pageCropHandles(
        sideKey: String,
        rect: CGRect,
        sourceSize: CGSize,
        croppedSize: CGSize,
        crop: Binding<EdgeInsetsPx>
    ) -> some View {
        let maxCropX = max(0, Int(sourceSize.width * 0.45))
        let maxCropY = max(0, Int(sourceSize.height * 0.45))
        let currentPxPerPtX = croppedSize.width / max(1, rect.width)
        let currentPxPerPtY = croppedSize.height / max(1, rect.height)

        return ZStack {
            Rectangle()
                .strokeBorder(Color.accentColor.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
                .allowsHitTesting(false)

            dragPill(vertical: true)
                .position(x: rect.minX + 6, y: rect.midY)
                .gesture(
                    DragGesture()
                        .onChanged { value in
                            let key = "\(sideKey)-left"
                            let drag = startDrag(for: key, current: crop.wrappedValue.left, pxPerPt: currentPxPerPtX)
                            let deltaPx = Int((value.translation.width * drag.pxPerPt).rounded())
                            crop.wrappedValue.left = max(0, min(maxCropX, drag.value + deltaPx))
                        }
                        .onEnded { _ in activeDragStart = nil }
                )

            dragPill(vertical: true)
                .position(x: rect.maxX - 6, y: rect.midY)
                .gesture(
                    DragGesture()
                        .onChanged { value in
                            let key = "\(sideKey)-right"
                            let drag = startDrag(for: key, current: crop.wrappedValue.right, pxPerPt: currentPxPerPtX)
                            let deltaPx = Int((-value.translation.width * drag.pxPerPt).rounded())
                            crop.wrappedValue.right = max(0, min(maxCropX, drag.value + deltaPx))
                        }
                        .onEnded { _ in activeDragStart = nil }
                )

            dragPill(vertical: false)
                .position(x: rect.midX, y: rect.minY + 6)
                .gesture(
                    DragGesture()
                        .onChanged { value in
                            let key = "\(sideKey)-top"
                            let drag = startDrag(for: key, current: crop.wrappedValue.top, pxPerPt: currentPxPerPtY)
                            let deltaPx = Int((value.translation.height * drag.pxPerPt).rounded())
                            crop.wrappedValue.top = max(0, min(maxCropY, drag.value + deltaPx))
                        }
                        .onEnded { _ in activeDragStart = nil }
                )

            dragPill(vertical: false)
                .position(x: rect.midX, y: rect.maxY - 6)
                .gesture(
                    DragGesture()
                        .onChanged { value in
                            let key = "\(sideKey)-bottom"
                            let drag = startDrag(for: key, current: crop.wrappedValue.bottom, pxPerPt: currentPxPerPtY)
                            let deltaPx = Int((-value.translation.height * drag.pxPerPt).rounded())
                            crop.wrappedValue.bottom = max(0, min(maxCropY, drag.value + deltaPx))
                        }
                        .onEnded { _ in activeDragStart = nil }
                )
        }
    }

    private func startDrag(for key: String, current: Int, pxPerPt: CGFloat) -> (value: Int, pxPerPt: CGFloat) {
        if let active = activeDragStart, active.key == key {
            return (active.value, active.pxPerPt)
        }
        activeDragStart = (key, current, pxPerPt)
        return (current, pxPerPt)
    }

    private func dragPill(vertical: Bool) -> some View {
        Capsule()
            .fill(Color.accentColor)
            .frame(width: vertical ? 6 : 26, height: vertical ? 26 : 6)
            .shadow(color: .black.opacity(0.3), radius: 2)
            .contentShape(Rectangle().inset(by: -8))
    }

    private func fittedRect(imageSize: CGSize, in container: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, container.width > 0, container.height > 0 else {
            return .zero
        }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(
            x: (container.width - w) / 2,
            y: (container.height - h) / 2,
            width: w,
            height: h
        )
    }
}
