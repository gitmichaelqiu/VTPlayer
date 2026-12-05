#if os(macOS) && DEBUG
import CoreImage
import CoreMedia
import XCTest
@testable import VTPlayer

final class SRFIPathComparisonTests: XCTestCase {
    private struct Configuration: Decodable {
        let video: String
        let width: Int
        let height: Int
        let superResolutionScale: Float?
        let startSeconds: Double
        let frameCount: Int
        let outputDirectory: String
    }

    func testTemporalFirst() async throws {
        try await compare(spatialFirst: false)
    }

    func testSpatialFirst() async throws {
        try await compare(spatialFirst: true)
    }

    private func compare(spatialFirst: Bool) async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let configURL = root.appendingPathComponent("tmp/srfi-comparison.json")
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            throw XCTSkip("Create tmp/srfi-comparison.json to run the SR/FI comparison.")
        }
        let config = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: configURL))
        XCTAssertGreaterThan(config.frameCount, 1)
        guard config.frameCount > 1 else { return }
        let superResolutionScale = config.superResolutionScale ?? 2
        let outputWidth = Int((Double(config.width) * Double(superResolutionScale)).rounded())
        let outputHeight = Int((Double(config.height) * Double(superResolutionScale)).rounded())
        guard VTFrameProcessorCoordinator.isLowLatencySuperResolutionSupported(
                  width: config.width,
                  height: config.height,
                  scale: superResolutionScale
              ),
              VTFrameProcessorCoordinator.isFrameInterpolationSupported(width: config.width, height: config.height),
              VTFrameProcessorCoordinator.isFrameInterpolationSupported(width: outputWidth, height: outputHeight) else {
            throw XCTSkip("The configured SR/FI path is unavailable on this Mac.")
        }

        let processor = VTFrameProcessorCoordinator(
            superResolutionLevel: superResolutionScale,
            frameInterpolationLevel: 2,
            preferSequentialSRFI: true
        )
        if spatialFirst { await processor.selectSpatialFirstForDiagnostics() }
        var sourceIndex = -1
        do {
            let sessionSetupStart = DispatchTime.now().uptimeNanoseconds
            try await processor.startSession(width: config.width, height: config.height)
            let sessionSetupMilliseconds = Double(
                DispatchTime.now().uptimeNanoseconds - sessionSetupStart
            ) / 1_000_000
            print("SRFI_COMPARISON sessionSetupMs=\(sessionSetupMilliseconds)")
            let padding = await processor.sourceFramePadding()
            let iterator = VTFrameSequence(
                url: URL(fileURLWithPath: config.video),
                startTime: CMTime(seconds: config.startSeconds, preferredTimescale: 600),
                extendedPixelsRight: padding.right,
                extendedPixelsBottom: padding.bottom
            ).makeAsyncIterator()
            var durations: [Double] = []
            var interpolatedFrame: VTFrame?
            for index in 0..<config.frameCount {
                sourceIndex = index
                guard let frame = try await iterator.next() else {
                    XCTFail("The fixture ended after \(index) source frames.")
                    break
                }
                let start = DispatchTime.now().uptimeNanoseconds
                let frames = try await processor.processFrame(frame)
                let seconds = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000_000
                if index > 0 {
                    XCTAssertEqual(frames.count, 2)
                    durations.append(seconds)
                    if index == config.frameCount / 2 {
                        interpolatedFrame = frames.first(where: \.isInterpolated)
                    }
                }
            }
            XCTAssertEqual(durations.count, config.frameCount - 1)
            if !durations.isEmpty {
                let sorted = durations.sorted()
                let mean = durations.reduce(0, +) / Double(durations.count)
                let p95 = sorted[Int(Double(sorted.count - 1) * 0.95)]
                print("SRFI_COMPARISON order=\(spatialFirst ? "spatial-first" : "temporal-first") scale=\(superResolutionScale)x samples=\(durations.count) meanMs=\(mean * 1000) p95Ms=\(p95 * 1000)")
            }
            let output = try XCTUnwrap(interpolatedFrame)
            XCTAssertEqual(CVPixelBufferGetWidth(output.buffer), outputWidth)
            XCTAssertEqual(CVPixelBufferGetHeight(output.buffer), outputHeight)
            let directory = URL(fileURLWithPath: config.outputDirectory, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let image = CIImage(cvPixelBuffer: output.buffer)
            let outputURL = directory.appendingPathComponent(spatialFirst ? "spatial-first.png" : "temporal-first.png")
            try CIContext().writePNGRepresentation(of: image, to: outputURL, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            await processor.endSession()
        } catch {
            print("SRFI_COMPARISON order=\(spatialFirst ? "spatial-first" : "temporal-first") sourceIndex=\(sourceIndex) error=\(error)")
            await processor.endSession()
            throw error
        }
    }
}
#endif
