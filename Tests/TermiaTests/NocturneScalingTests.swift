import AppKit
import XCTest
@testable import Termia

final class NocturneScalingTests: XCTestCase {
    func testSixKBackdropHasBoundedPixelsAndKeepsItsAspectRatio() throws {
        let size = CGSize(width: 3_008, height: 1_692)
        let scale = NocturneBackdrop.rasterScale(for: size, backingScale: 2)
        let image = try XCTUnwrap(NocturnePainting(palette: .night).render(size: size, scale: scale))
        XCTAssertLessThanOrEqual(image.width, 2_048)
        XCTAssertLessThanOrEqual(image.height, 2_048)
        XCTAssertLessThanOrEqual(image.bytesPerRow * image.height, 16 * 1_048_576)
        XCTAssertEqual(Double(image.width) / Double(image.height), Double(size.width / size.height), accuracy: 0.002)
    }

    func testOrdinaryAndRetinaSizesKeepTheirRequestedDefinition() {
        XCTAssertEqual(NocturneBackdrop.rasterScale(for: CGSize(width: 800, height: 600), backingScale: 1), 1)
        XCTAssertEqual(NocturneBackdrop.rasterScale(for: CGSize(width: 1_024, height: 768), backingScale: 2), 2)
    }
}
