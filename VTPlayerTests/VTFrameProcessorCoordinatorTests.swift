import CoreVideo
import XCTest
@testable import VTPlayer

final class VTFrameProcessorCoordinatorTests: XCTestCase {
    func testColorNormalizationUsesPropagationToReplaceExistingDestinationTag() async throws {
        let source = try makePixelBuffer()
        let destination = try makePixelBuffer()
        CVBufferSetAttachment(
            source,
            kCVImageBufferColorPrimariesKey,
            kCVImageBufferColorPrimaries_ITU_R_2020,
            .shouldPropagate
        )
        CVBufferSetAttachment(
            destination,
            kCVImageBufferColorPrimariesKey,
            kCVImageBufferColorPrimaries_ITU_R_709_2,
            .shouldPropagate
        )

        let coordinator = VTFrameProcessorCoordinator()
        await coordinator.propagateColorAttachments(from: source, to: destination)

        var mode: CVAttachmentMode = .shouldNotPropagate
        let value = CVBufferCopyAttachment(destination, kCVImageBufferColorPrimariesKey, &mode)
        XCTAssertEqual(value as? String, kCVImageBufferColorPrimaries_ITU_R_2020 as String)
        XCTAssertEqual(mode, .shouldPropagate)
    }

    func testInPlaceColorNormalizationPreservesValuesAndPropagationModes() async throws {
        let buffer = try makePixelBuffer()
        CVBufferSetAttachment(
            buffer,
            kCVImageBufferColorPrimariesKey,
            kCVImageBufferColorPrimaries_ITU_R_2020,
            .shouldNotPropagate
        )

        let coordinator = VTFrameProcessorCoordinator()
        await coordinator.propagateColorAttachments(from: buffer, to: buffer)

        var primariesMode: CVAttachmentMode = .shouldNotPropagate
        let primaries = CVBufferCopyAttachment(buffer, kCVImageBufferColorPrimariesKey, &primariesMode)
        XCTAssertEqual(primaries as? String, kCVImageBufferColorPrimaries_ITU_R_2020 as String)
        XCTAssertEqual(primariesMode, .shouldPropagate)

        for (key, expectedValue) in [
            (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2),
            (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        ] {
            var mode: CVAttachmentMode = .shouldNotPropagate
            let value = CVBufferCopyAttachment(buffer, key, &mode)
            XCTAssertEqual(value as? String, expectedValue as String)
            XCTAssertEqual(mode, .shouldPropagate)
        }
    }

    func testColorNormalizationCopiesSourceMetadataToDifferentBuffer() async throws {
        let source = try makePixelBuffer()
        let destination = try makePixelBuffer()
        let sourceAttachments: [(CFString, CFString)] = [
            (kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020),
            (kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ),
            (kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020)
        ]
        for (key, value) in sourceAttachments {
            CVBufferSetAttachment(source, key, value, .shouldNotPropagate)
        }
        CVBufferSetAttachment(
            destination,
            kCVImageBufferColorPrimariesKey,
            kCVImageBufferColorPrimaries_ITU_R_709_2,
            .shouldPropagate
        )

        let coordinator = VTFrameProcessorCoordinator()
        await coordinator.propagateColorAttachments(from: source, to: destination)

        for (key, expectedValue) in sourceAttachments {
            var mode: CVAttachmentMode = .shouldNotPropagate
            let value = CVBufferCopyAttachment(destination, key, &mode)
            XCTAssertEqual(value as? String, expectedValue as String)
            XCTAssertEqual(mode, .shouldPropagate)
        }
    }

    private func makePixelBuffer() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(
            CVPixelBufferCreate(
                kCFAllocatorDefault,
                4,
                4,
                kCVPixelFormatType_32BGRA,
                nil,
                &buffer
            ),
            kCVReturnSuccess
        )
        return try XCTUnwrap(buffer)
    }
}
