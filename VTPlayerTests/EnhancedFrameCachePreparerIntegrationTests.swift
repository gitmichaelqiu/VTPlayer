import AVFoundation
import CoreMedia
import XCTest
@testable import VTPlayer

final class EnhancedFrameCachePreparerIntegrationTests: XCTestCase {
    private struct FullCacheStorageConfiguration: Decodable {
        let video: String
        let width: Int
        let height: Int
        let superResolutionScale: Float
        let frameInterpolationLevel: Int
        let sourceFramesPerSecond: Double
        let displayTargetFrameRate: Int
    }

    func testQualitySuperResolutionBenchmarkCompletesWithMeasuredSamples() async throws {
        let url = URL(fileURLWithPath: "/Users/michaelqiu/Projects/03_App_macOS/VTPlayer_Resources/Demo/145907-787718807_medium.mp4")
        guard FileManager.default.fileExists(atPath: url.path),
              VTFrameProcessorCoordinator.isQualitySuperResolutionSupported(width: 1280, height: 720, scale: 4) else {
            throw XCTSkip("Quality SR fixture or device support is unavailable.")
        }
        var configuration = AppliedPipelineConfiguration.disabled
        configuration.qualitySuperResolutionScaleFactor = 4
        let preparer = EnhancedFrameCachePreparer(diskCache: .shared)
        let start = DispatchTime.now()
        let result = try await preparer.benchmark(
            url: url, width: 1280, height: 720, sourceFramesPerSecond: 59.94,
            configuration: configuration, qualityPrioritization: 1, preferSequentialSRFI: false
        )
        let seconds = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000_000
        print("Quality SR benchmark completed in \(seconds) seconds")
        XCTAssertGreaterThan(result.p95GroupSeconds, 0)
        XCTAssertGreaterThan(result.averageOutputBytesPerGroup, 0)
    }

    func testQualitySuperResolutionAndInterpolationProcessTogether() async throws {
        let url = URL(fileURLWithPath: "/Users/michaelqiu/Projects/03_App_macOS/VTPlayer_Resources/Demo/367266_medium.mp4")
        guard FileManager.default.fileExists(atPath: url.path),
              VTFrameProcessorCoordinator.isQualitySuperResolutionSupported(width: 1280, height: 720, scale: 4),
              VTFrameProcessorCoordinator.isFrameInterpolationSupported(width: 1280, height: 720) else {
            throw XCTSkip("Combination fixture or device support is unavailable.")
        }
        let coordinator = VTFrameProcessorCoordinator(frameInterpolationLevel: 2, qualitySuperResolutionScaleFactor: 4)
        try await coordinator.startSession(width: 1280, height: 720)
        let padding = await coordinator.sourceFramePadding()
        let iterator = VTFrameSequence(url: url, extendedPixelsRight: padding.right,
                                       extendedPixelsBottom: padding.bottom).makeAsyncIterator()
        let first = try await iterator.next()
        let second = try await iterator.next()
        _ = try await coordinator.processFrame(try XCTUnwrap(first))
        let frames = try await coordinator.processFrame(try XCTUnwrap(second))
        XCTAssertEqual(frames.count, 2)
        XCTAssertTrue(frames.contains(where: \.isInterpolated))
        XCTAssertTrue(frames.allSatisfy { CVPixelBufferGetWidth($0.buffer) == 5120 && CVPixelBufferGetHeight($0.buffer) == 2880 })
        await coordinator.endSession()
    }

    func testQualitySuperResolutionProducesVisiblePixels() async throws {
        let url = URL(fileURLWithPath: "/Users/michaelqiu/Projects/03_App_macOS/VTPlayer_Resources/Demo/145907-787718807_medium.mp4")
        guard FileManager.default.fileExists(atPath: url.path),
              VTFrameProcessorCoordinator.isQualitySuperResolutionSupported(width: 1280, height: 720, scale: 4) else {
            throw XCTSkip("Quality SR fixture or device support is unavailable.")
        }
        let coordinator = VTFrameProcessorCoordinator(qualitySuperResolutionScaleFactor: 4)
        try await coordinator.startSession(width: 1280, height: 720)
        let iterator = VTFrameSequence(url: url, startTime: CMTime(seconds: 2, preferredTimescale: 600)).makeAsyncIterator()
        let next = try await iterator.next()
        let source = try XCTUnwrap(next)
        let output = try await coordinator.processFrame(source)
        let frame = try XCTUnwrap(output.first)
        XCTAssertEqual(CVPixelBufferGetWidth(frame.buffer), 5120)
        XCTAssertEqual(CVPixelBufferGetHeight(frame.buffer), 2880)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(frame.buffer, .readOnly), kCVReturnSuccess)
        defer { CVPixelBufferUnlockBaseAddress(frame.buffer, .readOnly) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(frame.buffer, 0))
        let rowBytes = CVPixelBufferGetBytesPerRowOfPlane(frame.buffer, 0)
        let width = CVPixelBufferGetWidthOfPlane(frame.buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(frame.buffer, 0)
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        let samples = stride(from: 0, to: height, by: max(1, height / 16)).flatMap { y in
            stride(from: 0, to: width, by: max(1, width / 16)).map { x in pixels[y * rowBytes + x] }
        }
        XCTAssertGreaterThan(samples.max() ?? 0, 32, "format=\(CVPixelBufferGetPixelFormatType(frame.buffer)) size=\(width)x\(height) samples=\(samples.count)")
        await coordinator.endSession()
    }

    func testSpatialWarmupOutputMatchesFreshSession() async throws {
        let url = URL(fileURLWithPath: "/Users/michaelqiu/Projects/03_App_macOS/VTPlayer_Resources/Demo/145907-787718807_medium.mp4")
        guard FileManager.default.fileExists(atPath: url.path),
              VTFrameProcessorCoordinator.isLowLatencySuperResolutionSupported(width: 1280, height: 720, scale: 1.5) else {
            throw XCTSkip("Low-latency SR fixture or device support is unavailable.")
        }
        let iterator = VTFrameSequence(url: url, startTime: CMTime(seconds: 1, preferredTimescale: 600)).makeAsyncIterator()
        let warmCoordinator = VTFrameProcessorCoordinator(superResolutionLevel: 1.5)
        try await warmCoordinator.startSession(width: 1280, height: 720)
        let warmStart = DispatchTime.now().uptimeNanoseconds
        var target: VTFrame?
        var warmed: [VTFrame] = []
        for _ in 0..<61 {
            target = try await iterator.next()
            guard let frame = target else { break }
            warmed = try await warmCoordinator.processFrame(frame)
        }
        let warmMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - warmStart) / 1_000_000
        await warmCoordinator.endSession()
        let freshCoordinator = VTFrameProcessorCoordinator(superResolutionLevel: 1.5)
        try await freshCoordinator.startSession(width: 1280, height: 720)
        let freshStart = DispatchTime.now().uptimeNanoseconds
        let fresh = try await freshCoordinator.processFrame(try XCTUnwrap(target))
        let freshMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - freshStart) / 1_000_000
        let warmBuffer = try XCTUnwrap(warmed.first?.buffer)
        let freshBuffer = try XCTUnwrap(fresh.first?.buffer)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(warmBuffer, .readOnly), kCVReturnSuccess)
        XCTAssertEqual(CVPixelBufferLockBaseAddress(freshBuffer, .readOnly), kCVReturnSuccess)
        defer {
            CVPixelBufferUnlockBaseAddress(warmBuffer, .readOnly)
            CVPixelBufferUnlockBaseAddress(freshBuffer, .readOnly)
        }
        XCTAssertEqual(CVPixelBufferGetPlaneCount(warmBuffer), CVPixelBufferGetPlaneCount(freshBuffer))
        let visibleBytes = CVPixelBufferGetWidth(warmBuffer)
        for plane in 0..<CVPixelBufferGetPlaneCount(warmBuffer) {
            let warmBase = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(warmBuffer, plane))
            let freshBase = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(freshBuffer, plane))
            let warmStride = CVPixelBufferGetBytesPerRowOfPlane(warmBuffer, plane)
            let freshStride = CVPixelBufferGetBytesPerRowOfPlane(freshBuffer, plane)
            let height = CVPixelBufferGetHeightOfPlane(warmBuffer, plane)
            for row in 0..<height {
                XCTAssertEqual(memcmp(warmBase.advanced(by: row * warmStride),
                                      freshBase.advanced(by: row * freshStride), visibleBytes), 0)
            }
        }
        print("Spatial warmup 61 frames: \(warmMilliseconds) ms; single frame: \(freshMilliseconds) ms")
        await freshCoordinator.endSession()
    }

    func testCancelledFrameReaderThrowsCancellation() async {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await VTFrameSequence(url: URL(fileURLWithPath: "/tmp/unused.mov"))
                .makeAsyncIterator().next()
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled reading must not look like end of video")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testFrameReaderReportsUnreadableVideo() async {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        let iterator = VTFrameSequence(url: url).makeAsyncIterator()
        do {
            _ = try await iterator.next()
            XCTFail("An unreadable video should report a reader error")
        } catch {
            XCTAssertFalse(error is CancellationError)
        }
    }

    func testSparsePreparationReadsBackRealVideoToolboxOutput() async throws {
        let url = URL(fileURLWithPath: "/Users/michaelqiu/Projects/03_App_macOS/VTPlayer_Resources/Demo/145907-787718807_medium.mp4")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("The local macOS video fixture is unavailable.")
        }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let configuration = AppliedPipelineConfiguration(
            superResolutionLevel: 1.5,
            qualitySuperResolutionScaleFactor: 0,
            frameInterpolationLevel: 2,
            denoiseStrength: 0,
            motionBlurStrength: 0
        )
        let sourceRate = 59.94
        let preparer = EnhancedFrameCachePreparer(
            diskCache: EnhancedFrameDiskCache(rootDirectory: directory)
        )
        let benchmark = try await preparer.benchmark(
            url: url,
            width: 1280,
            height: 720,
            sourceFramesPerSecond: sourceRate,
            configuration: configuration,
            qualityPrioritization: 1,
            preferSequentialSRFI: false
        )
        XCTAssertGreaterThan(benchmark.averageOutputBytesPerGroup, 0)
        XCTAssertGreaterThan(benchmark.outputFramesPerGroup, 1)

        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let groupCount = Int((CMTimeGetSeconds(duration) * sourceRate).rounded(.up)) + 8
        let plan = SparseCachePlanner.makePlan(
            benchmark: benchmark,
            configuration: configuration,
            totalGroupCount: groupCount
        )
        let p50Milliseconds = benchmark.p50GroupSeconds * 1_000
        let p95Milliseconds = benchmark.p95GroupSeconds * 1_000
        let estimatedFullCoverageBytes = benchmark.averageOutputBytesPerGroup * Int64(groupCount)
        print(
            "SPARSE_CACHE_BENCHMARK: source=1280x720 sourceFPS=\(sourceRate) SR=1.5 FI=2 " +
            "sampleTarget=60 " +
            "p50GroupMs=\(p50Milliseconds) p95GroupMs=\(p95Milliseconds) " +
            "realTimeBudget=\(benchmark.meetsRealTimeProcessingBudget) " +
            "outputBufferBytesPerGroup=\(benchmark.averageOutputBytesPerGroup) " +
            "estimatedFullCoverageOutputBytes=\(estimatedFullCoverageBytes) " +
            "mode=\(plan.mode.rawValue) coveragePercent=\(plan.coveragePercent) " +
            "cachedGroups=\(plan.cachedGroupCount) totalGroups=\(groupCount)"
        )
        guard plan.mode == .sparse else {
            throw XCTSkip("This machine does not require sparse caching for the fixture.")
        }

        let preparationStart = DispatchTime.now().uptimeNanoseconds
        let result = try await preparer.prepareCache(
            url: url,
            width: 1280,
            height: 720,
            sourceFramesPerSecond: sourceRate,
            displayTargetFrameRate: 120,
            estimatedGroupCount: groupCount,
            plan: plan,
            configuration: configuration,
            qualityPrioritization: 1,
            preferSequentialSRFI: false,
            diskBudgetBytes: 100 * 1_024 * 1_024 * 1_024,
            estimatedRequiredBytes: Int64(Double(benchmark.averageOutputBytesPerGroup * Int64(groupCount)) * 1.2),
            benchmark: benchmark
        ) { _, _ in }
        let preparationMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - preparationStart) / 1_000_000
        XCTAssertEqual(result.mode, .sparse)
        XCTAssertFalse(result.status.availableGroupIndices.isEmpty)

        let diskCache = EnhancedFrameDiskCache(rootDirectory: directory)
        let cachedIndex = try XCTUnwrap(result.status.availableGroupIndices.sorted().first)
        let cachedFrames = try await diskCache.readGroup(cachedIndex, for: result.key)
        let frames = try XCTUnwrap(cachedFrames)
        XCTAssertFalse(frames.isEmpty)
        XCTAssertTrue(frames.allSatisfy { $0.presentationTimeStamp.isValid })
        let diskBytes = try cacheFileBytes(at: directory)
        print(
            "SPARSE_CACHE_PREPARATION: elapsedMs=\(preparationMilliseconds) " +
            "diskBytes=\(diskBytes) cachedGroups=\(result.status.availableGroupIndices.count) " +
            "readBackFrames=\(frames.count)"
        )
    }

    func testOptionalFullCacheStorageMeasurement() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let configURL = root.appendingPathComponent("tmp/full-cache-comparison.json")
        guard FileManager.default.fileExists(atPath: configURL.path) else {
            throw XCTSkip("Create tmp/full-cache-comparison.json to measure HEVC full-cache storage.")
        }
        let config = try JSONDecoder().decode(FullCacheStorageConfiguration.self, from: Data(contentsOf: configURL))
        let url = URL(fileURLWithPath: config.video)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("The configured full-cache fixture is unavailable.")
        }
        let outputWidth = Int((Double(config.width) * Double(config.superResolutionScale)).rounded())
        let outputHeight = Int((Double(config.height) * Double(config.superResolutionScale)).rounded())
        guard VTFrameProcessorCoordinator.isLowLatencySuperResolutionSupported(
                  width: config.width,
                  height: config.height,
                  scale: config.superResolutionScale
              ),
              VTFrameProcessorCoordinator.isFrameInterpolationSupported(width: config.width, height: config.height),
              VTFrameProcessorCoordinator.isFrameInterpolationSupported(width: outputWidth, height: outputHeight) else {
            throw XCTSkip("The configured SR/FI path is unavailable on this Mac.")
        }

        let configuration = AppliedPipelineConfiguration(
            superResolutionLevel: config.superResolutionScale,
            qualitySuperResolutionScaleFactor: 0,
            frameInterpolationLevel: config.frameInterpolationLevel,
            denoiseStrength: 0,
            motionBlurStrength: 0
        )
        let asset = AVURLAsset(url: url)
        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        let outputRate = min(
            Double(max(1, config.displayTargetFrameRate)),
            config.sourceFramesPerSecond * Double(max(1, config.frameInterpolationLevel))
        )
        let groupCount = Int((duration * config.sourceFramesPerSecond).rounded(.up)) + 8
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let diskCache = EnhancedFrameDiskCache(rootDirectory: directory)
        let preparer = EnhancedFrameCachePreparer(diskCache: diskCache)
        let benchmark = try await preparer.benchmark(
            url: url,
            width: config.width,
            height: config.height,
            sourceFramesPerSecond: config.sourceFramesPerSecond,
            configuration: configuration,
            qualityPrioritization: 1,
            preferSequentialSRFI: false
        )
        let plan = SparseCachePlan(
            mode: .full,
            coveragePercent: 100,
            coverageBitmap: Array(repeating: true, count: groupCount)
        )
        let estimatedBytes = EnhancedFrameCacheSizing.estimatedBytes(
            width: outputWidth,
            height: outputHeight,
            frameRate: outputRate,
            durationSeconds: duration
        )
        let preparationStart = DispatchTime.now().uptimeNanoseconds
        let result = try await preparer.prepareCache(
            url: url,
            width: config.width,
            height: config.height,
            sourceFramesPerSecond: config.sourceFramesPerSecond,
            displayTargetFrameRate: config.displayTargetFrameRate,
            estimatedGroupCount: groupCount,
            plan: plan,
            configuration: configuration,
            qualityPrioritization: 1,
            preferSequentialSRFI: false,
            diskBudgetBytes: 10 * 1_024 * 1_024 * 1_024,
            estimatedRequiredBytes: estimatedBytes,
            benchmark: benchmark
        ) { _, _ in }
        let preparationMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - preparationStart) / 1_000_000
        let diskBytes = try cacheFileBytes(at: directory)
        let chunkIndices = try await diskCache.encodedChunkIndices(for: result.key)
        let completed = try await diskCache.completedFullCache(for: result.key, duration: duration)
        let readbackStart = DispatchTime.now().uptimeNanoseconds
        var readbackSourceGroupCount = 0
        for chunkIndex in chunkIndices {
            guard let sourceGroupCount = try await diskCache.readEncodedChunkStreaming(
                chunkIndex,
                for: result.key,
                consumeFrame: { _ in }
            ) else {
                XCTFail("Expected encoded chunk \(chunkIndex) to be readable.")
                continue
            }
            readbackSourceGroupCount += sourceGroupCount
        }
        let readbackMilliseconds = Double(DispatchTime.now().uptimeNanoseconds - readbackStart) / 1_000_000

        XCTAssertEqual(result.mode, .full)
        XCTAssertFalse(result.status.availableGroupIndices.isEmpty)
        XCTAssertFalse(chunkIndices.isEmpty)
        XCTAssertNotNil(completed)
        XCTAssertEqual(readbackSourceGroupCount, result.status.availableGroupIndices.count)
        print(
            "FULL_CACHE_HEVC: source=\(config.width)x\(config.height) durationSeconds=\(duration) " +
            "sourceFPS=\(config.sourceFramesPerSecond) outputFPS=\(outputRate) " +
            "p95GroupMs=\(benchmark.p95GroupSeconds * 1_000) " +
            "prepareMs=\(preparationMilliseconds) estimatedBytes=\(estimatedBytes) " +
            "diskBytes=\(diskBytes) " +
            "estimateActualRatio=\(Double(estimatedBytes) / Double(max(1, diskBytes))) " +
            "encodedChunks=\(chunkIndices.count) cachedGroups=\(result.status.availableGroupIndices.count) " +
            "readbackMs=\(readbackMilliseconds) readbackGroups=\(readbackSourceGroupCount)"
        )
    }

    private func cacheFileBytes(at directory: URL) throws -> Int64 {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: Array(keys)
        )
        var totalBytes: Int64 = 0
        while let url = enumerator?.nextObject() as? URL {
            let values = try url.resourceValues(forKeys: keys)
            if values.isRegularFile == true {
                totalBytes += Int64(values.fileSize ?? 0)
            }
        }
        return totalBytes
    }
}
