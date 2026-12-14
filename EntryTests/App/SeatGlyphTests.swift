import GWMDesign
import SwiftUI
import UIKit
import XCTest

/// The ventilator and the heater share one seat outline; only the detail over the cushion
/// differs. These renders prove the fan is really drawn instead of copying the heat waves.
@MainActor
final class SeatGlyphTests: XCTestCase {
    private struct Rendered {
        let image: UIImage
        let ink: Int
    }

    func testVentilatedSeatDrawsItsOwnFan() throws {
        let heated = try render(VehicleGlyph(.heatedSeat, size: 38))
        let ventilated = try render(VehicleGlyph(.ventilatedSeat, size: 38))
        XCTAssertGreaterThan(heated.ink, 60, "加热座椅必须画出座椅轮廓与热气")
        XCTAssertGreaterThan(ventilated.ink, 60, "通风座椅必须画出座椅轮廓与风扇")
        XCTAssertNotEqual(try XCTUnwrap(heated.image.pngData()),
                          try XCTUnwrap(ventilated.image.pngData()),
                          "通风图标不能与加热图标相同")
        let difference = abs(ventilated.ink - heated.ink)
        XCTAssertGreaterThan(difference, heated.ink / 20,
                            "风扇与热气必须画出不同的笔画，而不是复用同一张图")
    }

    func testGlyphScalesIntoTheCompactControlSize() throws {
        let small = try render(VehicleGlyph(.ventilatedSeat, size: 19), side: 38)
        XCTAssertGreaterThan(small.ink, 40, "19pt 的通风图标仍必须可辨识")
    }

    private func render(_ view: some View, side: CGFloat = 76) throws -> Rendered {
        let renderer = ImageRenderer(content: view.foregroundStyle(Color.black).frame(width: side, height: side))
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.uiImage, "图标必须渲染出图像")
        let cg = try XCTUnwrap(image.cgImage)
        var pixels = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        let context = try XCTUnwrap(CGContext(
            data: &pixels, width: cg.width, height: cg.height, bitsPerComponent: 8,
            bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        var ink = 0
        for index in stride(from: 3, to: pixels.count, by: 4) where pixels[index] > 24 { ink += 1 }
        return Rendered(image: image, ink: ink)
    }
}
