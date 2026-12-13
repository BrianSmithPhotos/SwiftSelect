import CoreGraphics
import CoreML

/// Turns a photo into the RT-DETR bird detector's input tensor, as `scripts/build-bird-detector-model.py`
/// checks it: the whole frame squeezed to 640x640 (aspect not kept, nothing cropped), RGB scaled to
/// 0...1 with no mean/std normalising, planar [1, 3, 640, 640]. Boxes come back as fractions of
/// that square, so they map straight back onto the original frame whatever its shape.
///
/// The squeeze must be PIL's bilinear filter, which the model's own preprocessing uses. The
/// detector is sensitive to it: on the San Rafael frame, PIL bicubic or Lanczos, and every CGContext
/// interpolation quality, stretched the Great Blue Heron's box down over its reflection (0.15 tall
/// instead of 0.11), and `.medium` also reported one egret twice. No CGContext setting matches, so
/// `PILBilinearResampler` reproduces PIL's filter.
public enum BirdDetectorInput {
    public static let side = 640

    public static func pixels(from image: CGImage) throws -> MLMultiArray {
        let source = rgba(image)
        let resized = PILBilinearResampler.resize(source, width: image.width, height: image.height, to: side)
        let array = try MLMultiArray(
            shape: [1, 3, NSNumber(value: side), NSNumber(value: side)], dataType: .float32)
        let plane = side * side
        array.withUnsafeMutableBufferPointer(ofType: Float.self) { out, _ in
            for pixel in 0..<plane {
                for channel in 0..<3 {
                    out[channel * plane + pixel] = Float(resized[pixel * 4 + channel]) / 255
                }
            }
        }
        return array
    }

    /// The image's own pixels as sRGB RGBA, top row first: drawn at its own size, so no resampling.
    static func rgba(_ image: CGImage) -> [UInt8] {
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        pixels.withUnsafeMutableBytes { buffer in
            let context = CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8,
                bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return pixels
    }
}

/// PIL's `Image.resize(..., BILINEAR)` (Pillow's Resample.c): a triangle filter widened by the
/// scale factor when shrinking, so every source pixel counts, applied horizontally then vertically
/// with 22-bit fixed-point weights and the result rounded to 8 bits between passes.
enum PILBilinearResampler {
    private static let precisionBits = 22
    /// Added before the shift so it rounds to nearest instead of down.
    private static let half = 1 << (precisionBits - 1)

    /// RGBA8 rows in, RGBA8 rows out, `side` x `side`.
    static func resize(_ pixels: [UInt8], width: Int, height: Int, to side: Int) -> [UInt8] {
        let horizontal = resizeRows(pixels, width: width, height: height, to: side)
        return resizeColumns(horizontal, width: side, height: height, to: side)
    }

    /// Each row from `width` pixels to `outputWidth`.
    private static func resizeRows(_ input: [UInt8], width: Int, height: Int, to outputWidth: Int) -> [UInt8] {
        let weights = coefficients(inputSize: width, outputSize: outputWidth)
        var output = [UInt8](repeating: 0, count: height * outputWidth * 4)
        input.withUnsafeBufferPointer { source in
            output.withUnsafeMutableBufferPointer { out in
                for row in 0..<height {
                    let rowStart = row * width * 4
                    for x in 0..<outputWidth {
                        let (first, taps) = weights[x]
                        // Four locals, not a small array: an array per output pixel is very slow in debug builds.
                        var (red, green, blue, alpha) = (half, half, half, half)
                        var pixel = rowStart + first * 4
                        for weight in taps {
                            red += Int(source[pixel]) * weight
                            green += Int(source[pixel + 1]) * weight
                            blue += Int(source[pixel + 2]) * weight
                            alpha += Int(source[pixel + 3]) * weight
                            pixel += 4
                        }
                        let target = (row * outputWidth + x) * 4
                        out[target] = UInt8(clamping: red >> precisionBits)
                        out[target + 1] = UInt8(clamping: green >> precisionBits)
                        out[target + 2] = UInt8(clamping: blue >> precisionBits)
                        out[target + 3] = UInt8(clamping: alpha >> precisionBits)
                    }
                }
            }
        }
        return output
    }

    /// Each column from `height` pixels to `outputHeight`: whole source rows are added at a time,
    /// so memory is read in order.
    private static func resizeColumns(_ input: [UInt8], width: Int, height: Int, to outputHeight: Int) -> [UInt8] {
        let weights = coefficients(inputSize: height, outputSize: outputHeight)
        let rowLength = width * 4
        var output = [UInt8](repeating: 0, count: outputHeight * rowLength)
        let sums = UnsafeMutableBufferPointer<Int>.allocate(capacity: rowLength)
        defer { sums.deallocate() }
        input.withUnsafeBufferPointer { source in
            output.withUnsafeMutableBufferPointer { out in
                for y in 0..<outputHeight {
                    let (first, taps) = weights[y]
                    sums.update(repeating: half)
                    var rowStart = first * rowLength
                    for weight in taps {
                        for index in 0..<rowLength { sums[index] += Int(source[rowStart + index]) * weight }
                        rowStart += rowLength
                    }
                    let target = y * rowLength
                    for index in 0..<rowLength { out[target + index] = UInt8(clamping: sums[index] >> precisionBits) }
                }
            }
        }
        return output
    }

    /// Per output pixel: the first source pixel and the fixed-point weight of each one from there.
    static func coefficients(inputSize: Int, outputSize: Int) -> [(first: Int, weights: [Int])] {
        let scale = Double(inputSize) / Double(outputSize)
        let filterScale = max(scale, 1)
        let support = filterScale  // the triangle reaches 1 pixel each side, widened when shrinking
        return (0..<outputSize).map { index in
            let centre = (Double(index) + 0.5) * scale
            let first = max(Int(centre - support + 0.5), 0)
            let last = min(Int(centre + support + 0.5), inputSize)
            let raw = (first..<last).map { source in
                max(0, 1 - abs((Double(source) - centre + 0.5) / filterScale))
            }
            let total = raw.reduce(0, +)
            let fixed = raw.map { weight -> Int in
                let scaled = weight / total * Double(1 << precisionBits)
                return Int(scaled < 0 ? scaled - 0.5 : scaled + 0.5)
            }
            return (first, fixed)
        }
    }
}
