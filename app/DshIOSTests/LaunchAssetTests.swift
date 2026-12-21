import UIKit
import XCTest
@testable import DshIOS

final class LaunchAssetTests: XCTestCase {
    @MainActor
    func testLaunchMarkUsesFishInBothAppearances() throws {
        let screen = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "UILaunchScreen") as? [String: Any])
        XCTAssertEqual(screen["UIImageName"] as? String, "LaunchMark")
        let preview = try XCTUnwrap(UIImage(named: "AppIconPreview/Default"))
        let expected = try samples(preview)
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            let mark = try XCTUnwrap(UIImage(named: "LaunchMark", in: .main, compatibleWith: traits))
            XCTAssertEqual(mark.size, CGSize(width: 72, height: 72))
            let actual = try samples(mark)
            let error = zip(expected, actual).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
            // The preview and launch mark are rasterized at different scales.
            XCTAssertLessThan(Double(error) / Double(actual.count), 12)
        }
    }

    // Compare the illustration without the rounded corners, using the same RGB space.
    @MainActor
    private func samples(_ image: UIImage) throws -> [UInt8] {
        let source = try XCTUnwrap(image.cgImage)
        var bytes = [UInt8](repeating: 0, count: 32 * 32 * 4)
        try bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            let context = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: 32, height: 32,
                                                bitsPerComponent: 8, bytesPerRow: 128,
                                                space: CGColorSpaceCreateDeviceRGB(),
                                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.interpolationQuality = .high
            context.draw(source, in: CGRect(x: -8, y: -8, width: 48, height: 48))
        }
        return bytes
    }
}
