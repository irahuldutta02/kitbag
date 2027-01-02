import CoreGraphics
import Foundation
import KitbagCore

/// Makes PNGs much smaller the way pngquant does: the picture is reduced to a palette of at most
/// 256 colors (with dithering so gradients stay smooth), keeping transparency, and written as an
/// indexed PNG. Core Graphics reads the picture; Rust does the rest.
enum PNGQuantizer {
  struct Failure: Error {}

  static func write(_ image: CGImage, colors: Int, to url: URL) throws {
    let w = image.width, h = image.height
    guard w > 0, h > 0, let space = CGColorSpace(name: CGColorSpace.sRGB) else { throw Failure() }
    var px = [UInt8](repeating: 0, count: w * h * 4)
    let drawn: Bool = px.withUnsafeMutableBytes { buf in
      guard let ctx = CGContext(
        data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return false }
      ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
      return true
    }
    guard drawn else { throw Failure() }

    try backend {
      try writePalettePng(
        pixels: Data(px), width: UInt32(w), height: UInt32(h), colors: UInt32(clamping: colors), path: url.path)
    }
  }
}
