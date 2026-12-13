import CoreGraphics
import CoreML

/// Turns a photo into BioCLIP 2's input tensor, reproducing open_clip's preprocessing: short side
/// resized to 224, centre crop, CLIP mean/std normalisation, planar RGB [1, 3, 224, 224].
///
/// The crop arithmetic must match torchvision exactly. Resize truncates the long side (5184x3888
/// becomes 298x224, not 299) and CenterCrop rounds its offset with Python's round(), halves to
/// even. Rounding the width instead shifted the crop half a pixel, and that alone cut a real Least
/// Sandpiper's score from 0.76 to 0.60. CGContext's `.high` resize matched PyTorch's bicubic better than vImage's Lanczos.
public enum BirdClassifierInput {
    public static let side = 224
    private static let mean: [Float] = [0.48145466, 0.4578275, 0.40821073]
    private static let std: [Float] = [0.26862954, 0.26130258, 0.27577711]

    /// Where the resized image is drawn in the 224x224 crop: a negative origin is the cropped margin.
    static func drawRect(width: Int, height: Int) -> CGRect {
        let scale = Double(side) / Double(min(width, height))
        let resizedWidth = Double(Int(Double(width) * scale))
        let resizedHeight = Double(Int(Double(height) * scale))
        let left = ((resizedWidth - Double(side)) / 2).rounded(.toNearestOrEven)
        let top = ((resizedHeight - Double(side)) / 2).rounded(.toNearestOrEven)
        // CGContext's y runs up from the bottom, so the margin given is the bottom one.
        let bottom = resizedHeight - Double(side) - top
        return CGRect(x: -left, y: -bottom, width: resizedWidth, height: resizedHeight)
    }

    public static func pixels(from image: CGImage) throws -> MLMultiArray {
        let context = CGContext(
            data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.interpolationQuality = .high
        context.draw(image, in: drawRect(width: image.width, height: image.height))
        let rgba = context.data!.assumingMemoryBound(to: UInt8.self)

        let array = try MLMultiArray(
            shape: [1, 3, NSNumber(value: side), NSNumber(value: side)], dataType: .float32)
        let plane = side * side
        array.withUnsafeMutableBufferPointer(ofType: Float.self) { out, _ in
            for pixel in 0..<plane {
                for channel in 0..<3 {
                    let value = Float(rgba[pixel * 4 + channel]) / 255
                    out[channel * plane + pixel] = (value - mean[channel]) / std[channel]
                }
            }
        }
        return array
    }
}
