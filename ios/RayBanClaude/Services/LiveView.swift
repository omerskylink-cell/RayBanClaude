import UIKit

/// The last seconds of the live video. Runs only on the iPhone: it notices when the scene changes, so that
/// Claude only gets a look when there is something new – and then sees what happened just before as well.
@MainActor
final class LiveView {

    private struct Moment {
        let image: UIImage
        let date: Date
        let signature: [UInt8]
    }

    /// Look back this far
    private let history: TimeInterval = 8
    /// Earlier moments shown next to the current picture
    private let earlierCount = 3
    /// Average brightness difference (0–255) from which a scene counts as changed / as still moving
    private let changeThreshold = 14.0
    private let motionThreshold = 22.0
    private static let probeSide = 16
    private static let jpegQuality: CGFloat = 0.8
    /// Long side of the small picture in pixels
    private static let smallLongSide: CGFloat = 640

    private var moments: [Moment] = []
    private var lastFrame: Data?
    private var lastSent: [UInt8]?
    private(set) var lastSentAt = Date.distantPast

    /// Explains the picture to Claude
    static let hint = "[Live view: the large picture is now; the small row below shows the seconds before, oldest on the left]"

    func reset() {
        moments = []
        lastFrame = nil
        lastSent = nil
        lastSentAt = .distantPast
    }

    /// Adds a video frame. Returns false if it is the same frame as before.
    @discardableResult
    func add(_ jpeg: Data) -> Bool {
        guard jpeg != lastFrame, let image = UIImage(data: jpeg), let signature = Self.signature(of: image) else { return false }
        lastFrame = jpeg
        let now = Date()
        moments.append(Moment(image: image, date: now, signature: signature))
        moments.removeAll { now.timeIntervalSince($0.date) > history }
        return true
    }

    /// Something different from the last look at Claude?
    var hasChanged: Bool {
        guard let current = moments.last else { return false }
        guard let lastSent else { return true }
        return Self.difference(current.signature, lastSent) >= changeThreshold
    }

    /// The head is not turning right now (otherwise the picture is blurred)
    var isSteady: Bool {
        guard moments.count >= 2 else { return false }
        return Self.difference(moments[moments.count - 1].signature, moments[moments.count - 2].signature) < motionThreshold
    }

    /// Small single picture for automatic looks – a fraction of the usage of `snapshot`
    func smallPicture(maxAge: TimeInterval = 3) -> Data? {
        guard let current = moments.last, Date().timeIntervalSince(current.date) <= maxAge else { return nil }
        let size = current.image.size
        guard size.width > 0, size.height > 0 else { return nil }
        lastSent = current.signature
        lastSentAt = Date()
        let factor = min(1, Self.smallLongSide / max(size.width, size.height))
        let target = CGSize(width: (size.width * factor).rounded(), height: (size.height * factor).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).jpegData(withCompressionQuality: Self.jpegQuality) { _ in
            current.image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    /// Current picture in full size, below it a row with the seconds before. Nil without a fresh picture.
    func snapshot(maxAge: TimeInterval = 3) -> Data? {
        guard let current = moments.last, Date().timeIntervalSince(current.date) <= maxAge else { return nil }
        lastSent = current.signature
        lastSentAt = Date()

        let earlier = earlierMoments()
        let size = current.image.size
        guard !earlier.isEmpty, size.width > 0, size.height > 0 else {
            return current.image.jpegData(compressionQuality: Self.jpegQuality)
        }
        let thumbWidth = size.width / CGFloat(earlierCount)
        let thumbHeight = thumbWidth * size.height / size.width
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let canvas = CGSize(width: size.width, height: size.height + thumbHeight)
        return UIGraphicsImageRenderer(size: canvas, format: format).jpegData(withCompressionQuality: Self.jpegQuality) { context in
            UIColor.black.setFill()
            context.fill(CGRect(origin: .zero, size: canvas))
            current.image.draw(in: CGRect(origin: .zero, size: size))
            for (index, moment) in earlier.enumerated() {
                moment.image.draw(in: CGRect(x: CGFloat(index) * thumbWidth, y: size.height, width: thumbWidth, height: thumbHeight))
            }
        }
    }

    /// Evenly spread over the history, oldest first, without the current one
    private func earlierMoments() -> [Moment] {
        let past = Array(moments.dropLast())
        guard past.count > earlierCount else { return past }
        return (0..<earlierCount).map { past[$0 * (past.count - 1) / (earlierCount - 1)] }
    }

    // MARK: Comparison

    private static func signature(of image: UIImage) -> [UInt8]? {
        guard let cgImage = image.cgImage else { return nil }
        let side = probeSide
        var pixels = [UInt8](repeating: 0, count: side * side)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                bytesPerRow: side, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return drawn ? pixels : nil
    }

    private static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 255 }
        return Double(zip(a, b).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(a.count)
    }
}
