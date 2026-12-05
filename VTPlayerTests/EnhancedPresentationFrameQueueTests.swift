import CoreMedia
import CoreVideo
import XCTest
@testable import VTPlayer

final class EnhancedPresentationFrameQueueTests: XCTestCase {
    func testResetRejectsInFlightFramesFromPreviousSeek() throws {
        let queue = EnhancedPresentationFrameQueue(capacityBytes: 4096, capacityFrames: 1, generation: 7)
        let oldEpoch = queue.currentEpoch()
        let first = try makeFrame(time: CMTime(seconds: 1, preferredTimescale: 600), interpolated: false)
        let second = try makeFrame(time: CMTime(seconds: 2, preferredTimescale: 600), interpolated: false)
        XCTAssertEqual(queue.enqueue(first, generation: 7, epoch: oldEpoch), .enqueued)
        XCTAssertEqual(queue.enqueue(second, generation: 7, epoch: oldEpoch), .capacityExceeded)
        queue.reset(generation: 7)
        let currentEpoch = queue.currentEpoch()
        XCTAssertNotEqual(oldEpoch, currentEpoch)
        XCTAssertEqual(queue.enqueue(second, generation: 7, epoch: oldEpoch), .rejected)
        XCTAssertEqual(queue.enqueue(second, generation: 7, epoch: currentEpoch), .enqueued)
        XCTAssertEqual(queue.snapshot().frameCount, 1)
    }

    func testQueueSnapshotIncludesOccupancyAndCapacity() throws {
        let queue = EnhancedPresentationFrameQueue(capacityBytes: 4096, capacityFrames: 2, generation: 1)
        let frame = try makeFrame(time: .zero, interpolated: false)
        let expectedBytes = CVPixelBufferGetDataSize(frame.buffer)

        XCTAssertEqual(queue.enqueue(frame, generation: 1), .enqueued)

        let snapshot = queue.snapshot()
        XCTAssertEqual(snapshot.frameCount, 1)
        XCTAssertEqual(snapshot.byteUsage, expectedBytes)
        XCTAssertEqual(snapshot.byteCapacity, 4096)
        XCTAssertEqual(snapshot.frameCapacity, 2)
        XCTAssertEqual(snapshot.capacityWaiterCount, 0)
    }

    @MainActor
    func testProcessedFrameCacheChangeSignalWakesAllWaiters() async {
        let signal = ProcessedFrameCacheChangeSignal()
        let first = Task { @MainActor in await signal.waitForChange() }
        let second = Task { @MainActor in await signal.waitForChange() }
        await waitForCacheChangeWaiters(2, on: signal)

        signal.signal()

        let firstChanged = await first.value
        let secondChanged = await second.value
        XCTAssertTrue(firstChanged)
        XCTAssertTrue(secondChanged)
        XCTAssertEqual(signal.pendingWaiterCountForTesting, 0)
    }

    @MainActor
    func testProcessedFrameCacheChangeSignalCanCancelWaiter() async {
        let signal = ProcessedFrameCacheChangeSignal()
        let waiter = Task { @MainActor in await signal.waitForChange() }
        await waitForCacheChangeWaiters(1, on: signal)

        waiter.cancel()

        let changed = await waiter.value
        XCTAssertFalse(changed)
        XCTAssertEqual(signal.pendingWaiterCountForTesting, 0)
    }

    func testOnlyStatelessSpatialPipelineSkipsWarmupProcessing() {
        var configuration = AppliedPipelineConfiguration.disabled
        configuration.superResolutionLevel = 2
        XCTAssertTrue(PlaybackWarmupPolicy.canSkipProcessing(configuration))
        configuration.frameInterpolationLevel = 2
        XCTAssertFalse(PlaybackWarmupPolicy.canSkipProcessing(configuration))
        configuration.frameInterpolationLevel = 0
        configuration.denoiseStrength = 0.5
        XCTAssertFalse(PlaybackWarmupPolicy.canSkipProcessing(configuration))
        configuration.denoiseStrength = 0
        configuration.motionBlurStrength = 1
        XCTAssertFalse(PlaybackWarmupPolicy.canSkipProcessing(configuration))
        configuration.motionBlurStrength = 0
        configuration.qualitySuperResolutionScaleFactor = 4
        XCTAssertFalse(PlaybackWarmupPolicy.canSkipProcessing(configuration))
    }

    func testHighRateLiveInterpolationUsesDedicatedPresentation() {
        XCTAssertTrue(MacDedicatedPresentationPolicy.shouldUseLiveQueue(
            sourceFramesPerSecond: 25,
            frameInterpolationLevel: 4,
            screenMaximumFramesPerSecond: 120
        ))
        XCTAssertTrue(MacDedicatedPresentationPolicy.shouldUseLiveQueue(
            sourceFramesPerSecond: 25,
            frameInterpolationLevel: 2,
            screenMaximumFramesPerSecond: 120
        ))
        XCTAssertFalse(MacDedicatedPresentationPolicy.shouldUseLiveQueue(
            sourceFramesPerSecond: 25,
            frameInterpolationLevel: 4,
            screenMaximumFramesPerSecond: 60
        ))
    }

    func testFullCachePresentationRejectsStaleGenerationAndStoppedPlayback() {
        XCTAssertTrue(FullCachePresentationGeneration.accepts(
            driverGeneration: 7,
            activeGeneration: 7,
            isPlaying: true,
            isPaused: false,
            isBuffering: false
        ))
        XCTAssertFalse(FullCachePresentationGeneration.accepts(
            driverGeneration: 7,
            activeGeneration: 8,
            isPlaying: true,
            isPaused: false,
            isBuffering: false
        ))
        XCTAssertFalse(FullCachePresentationGeneration.accepts(
            driverGeneration: 7,
            activeGeneration: 7,
            isPlaying: true,
            isPaused: true,
            isBuffering: false
        ))
        XCTAssertFalse(FullCachePresentationGeneration.accepts(
            driverGeneration: 7,
            activeGeneration: 7,
            isPlaying: true,
            isPaused: false,
            isBuffering: true
        ))
    }

    func testDisplaySchedulingWaitsForPreroll() {
        XCTAssertFalse(EnhancedDisplaySchedulingPolicy.shouldStart(
            isPlaying: true,
            isPaused: false,
            isBuffering: true,
            isInitializingPipeline: false,
            requiresFullCachePreroll: true,
            fullCacheFrameCount: 8
        ))
        XCTAssertFalse(EnhancedDisplaySchedulingPolicy.shouldStart(
            isPlaying: true,
            isPaused: false,
            isBuffering: false,
            isInitializingPipeline: false,
            requiresFullCachePreroll: true,
            fullCacheFrameCount: 0
        ))
        XCTAssertFalse(EnhancedDisplaySchedulingPolicy.shouldStart(
            isPlaying: true,
            isPaused: false,
            isBuffering: false,
            isInitializingPipeline: true,
            requiresFullCachePreroll: true,
            fullCacheFrameCount: 8
        ))
        XCTAssertFalse(EnhancedDisplaySchedulingPolicy.shouldStart(
            isPlaying: true,
            isPaused: false,
            isBuffering: false,
            isInitializingPipeline: false,
            requiresFullCachePreroll: true,
            fullCacheFrameCount: nil
        ))
        XCTAssertTrue(EnhancedDisplaySchedulingPolicy.shouldStart(
            isPlaying: true,
            isPaused: false,
            isBuffering: false,
            isInitializingPipeline: false,
            requiresFullCachePreroll: true,
            fullCacheFrameCount: 8
        ))
        XCTAssertTrue(EnhancedDisplaySchedulingPolicy.shouldStart(
            isPlaying: true,
            isPaused: false,
            isBuffering: false,
            isInitializingPipeline: false,
            requiresFullCachePreroll: false,
            fullCacheFrameCount: nil
        ))
    }

    func testDedicatedSchedulerFallsBackWhenItCannotSubmit() {
        XCTAssertTrue(EnhancedDisplaySchedulingPolicy.shouldFallbackFromDedicatedDriver(
            callbacks: 0,
            queuedFrames: 0,
            submittedFrames: 0,
            presentedFrames: 0
        ))
        XCTAssertFalse(EnhancedDisplaySchedulingPolicy.shouldFallbackFromDedicatedDriver(
            callbacks: 20,
            queuedFrames: 0,
            submittedFrames: 0,
            presentedFrames: 0
        ))
        XCTAssertTrue(EnhancedDisplaySchedulingPolicy.shouldFallbackFromDedicatedDriver(
            callbacks: 20,
            queuedFrames: 12,
            submittedFrames: 0,
            presentedFrames: 0
        ))
        XCTAssertFalse(EnhancedDisplaySchedulingPolicy.shouldFallbackFromDedicatedDriver(
            callbacks: 20,
            queuedFrames: 12,
            submittedFrames: 8,
            presentedFrames: 0
        ))
        XCTAssertFalse(EnhancedDisplaySchedulingPolicy.shouldFallbackFromDedicatedDriver(
            callbacks: 20,
            queuedFrames: 12,
            submittedFrames: 8,
            presentedFrames: 8
        ))
    }

    func testDisplayTargetClockExtrapolatesToPredictedPresentation() {
        XCTAssertEqual(
            DisplayTargetClock.presentationSeconds(
                currentPresentationSeconds: 12,
                targetHostTime: 20.008,
                currentHostTime: 20,
                playbackRate: 1
            ),
            12.008,
            accuracy: 0.000_001
        )
        XCTAssertEqual(
            DisplayTargetClock.presentationSeconds(
                currentPresentationSeconds: 12,
                targetHostTime: 20.008,
                currentHostTime: 20,
                playbackRate: 2
            ),
            12.016,
            accuracy: 0.000_001
        )
    }

    func testNewestDueSelectionDropsOnlySupersededInterpolation() throws {
        let queue = EnhancedPresentationFrameQueue(
            capacityBytes: 1_000_000,
            capacityFrames: 8,
            generation: 1
        )
        let frames = try [
            makeFrame(time: .zero, interpolated: false),
            makeFrame(time: CMTime(value: 1, timescale: 120), interpolated: true),
            makeFrame(time: CMTime(value: 2, timescale: 120), interpolated: true)
        ]
        XCTAssertTrue(queue.enqueue(contentsOf: frames, generation: 1))

        let selection = queue.dequeueNewestDue(
            at: 0.02,
            after: CMTime(value: -1, timescale: 120),
            catchesUpInterpolation: true
        )
        XCTAssertEqual(selection?.frame.presentationTimeStamp, frames[2].presentationTimeStamp)
        XCTAssertEqual(selection?.droppedInterpolatedFrames, 1)
        XCTAssertEqual(queue.snapshot().frameCount, 0)
    }

    func testLateSourceFramesCatchUpToPresentationClock() throws {
        let queue = EnhancedPresentationFrameQueue(capacityBytes: 1_000_000, capacityFrames: 8, generation: 1)
        let frames = try (0..<6).map {
            try makeFrame(time: CMTime(value: Int64($0), timescale: 30), interpolated: false)
        }
        XCTAssertTrue(queue.enqueue(contentsOf: frames, generation: 1))
        let selection = queue.dequeueNewestDue(at: 0.14, after: CMTime(value: -1, timescale: 30),
                                               catchesUpInterpolation: true)
        XCTAssertEqual(selection?.frame.presentationTimeStamp, frames[4].presentationTimeStamp)
        XCTAssertEqual(queue.snapshot().frameCount, 1)
    }

    func testResetRejectsFramesFromSupersededGeneration() throws {
        let queue = EnhancedPresentationFrameQueue(
            capacityBytes: 1_000_000,
            capacityFrames: 2,
            generation: 1
        )
        let frame = try makeFrame(time: .zero, interpolated: false)
        queue.reset(generation: 2)

        XCTAssertFalse(queue.enqueue(contentsOf: [frame], generation: 1))
        XCTAssertTrue(queue.enqueue(contentsOf: [frame], generation: 2))
    }

    func testPrerollNotificationIsClaimedOnceForCurrentQueueGeneration() throws {
        let queue = EnhancedPresentationFrameQueue(
            capacityBytes: 1_000_000,
            capacityFrames: 4,
            generation: 1
        )
        let first = try makeFrame(time: .zero, interpolated: false)
        let second = try makeFrame(time: CMTime(value: 1, timescale: 120), interpolated: true)

        XCTAssertFalse(queue.claimPrerollNotification(generation: 2, minimumFrameCount: 2))
        XCTAssertEqual(queue.enqueue(first, generation: 1), .enqueued)
        XCTAssertFalse(queue.claimPrerollNotification(generation: 1, minimumFrameCount: 2))
        XCTAssertEqual(queue.enqueue(second, generation: 1), .enqueued)
        XCTAssertTrue(queue.claimPrerollNotification(generation: 1, minimumFrameCount: 2))
        XCTAssertFalse(queue.claimPrerollNotification(generation: 1, minimumFrameCount: 2))

        queue.reset(generation: 2)
        XCTAssertFalse(queue.claimPrerollNotification(generation: 1, minimumFrameCount: 1))
        XCTAssertEqual(queue.enqueue(first, generation: 2), .enqueued)
        XCTAssertTrue(queue.claimPrerollNotification(generation: 2, minimumFrameCount: 1))
    }

    func testReaderControlPreservesExactPresentationTimeAcrossSeeks() {
        let queue = EnhancedPresentationFrameQueue(capacityBytes: 1_000_000, capacityFrames: 4, generation: 4)
        let control = EnhancedPresentationReaderControl(
            startTime: CMTime(value: 59_940, timescale: 10_000),
            generation: 4,
            queue: queue
        )
        XCTAssertEqual(control.request().presentationTime, CMTime(value: 59_940, timescale: 10_000))
        XCTAssertEqual(control.request().generation, 4)
        XCTAssertEqual(control.request().revision, 0)

        control.requestSeek(to: CMTime(value: 1001, timescale: 60_000))
        XCTAssertEqual(control.request().presentationTime, CMTime(value: 1001, timescale: 60_000))
        XCTAssertEqual(control.request().generation, 5)
        XCTAssertEqual(control.request().revision, 1)
        XCTAssertEqual(control.request().queueEpoch, queue.currentEpoch())
    }

    func testReaderControlSeekResetsQueueAndWakesAllWaiters() async throws {
        let queue = EnhancedPresentationFrameQueue(capacityBytes: 1_000_000, capacityFrames: 1, generation: 1)
        let control = EnhancedPresentationReaderControl(startTime: .zero, generation: 1, queue: queue)
        let frame = try makeFrame(time: .zero, interpolated: false)
        XCTAssertEqual(queue.enqueue(frame, generation: 1), .enqueued)
        let oldRequest = control.request()
        let firstWaiter = Task { try await control.waitForChange(afterRevision: oldRequest.revision) }
        let secondWaiter = Task { try await control.waitForChange(afterRevision: oldRequest.revision) }
        await waitForReaderControlWaiters(2, on: control)

        control.requestSeek(to: CMTime(value: 120, timescale: 60))

        let firstRequest = try await firstWaiter.value
        let secondRequest = try await secondWaiter.value
        XCTAssertEqual(firstRequest.revision, 1)
        XCTAssertEqual(secondRequest.revision, 1)
        XCTAssertEqual(firstRequest.presentationTime, CMTime(value: 120, timescale: 60))
        XCTAssertNotEqual(firstRequest.queueEpoch, oldRequest.queueEpoch)
        XCTAssertEqual(queue.snapshot().frameCount, 0)
        XCTAssertEqual(queue.enqueue(frame, generation: 1, epoch: oldRequest.queueEpoch), .rejected)
    }

    func testReaderControlWaitCanBeCancelledWithoutAnotherSeek() async throws {
        let queue = EnhancedPresentationFrameQueue(capacityBytes: 1_000_000, capacityFrames: 1, generation: 1)
        let control = EnhancedPresentationReaderControl(startTime: .zero, generation: 1, queue: queue)
        let revision = control.request().revision
        let waiter = Task { try await control.waitForChange(afterRevision: revision) }
        await waitForReaderControlWaiters(1, on: control)

        waiter.cancel()

        do {
            _ = try await waiter.value
            XCTFail("A cancelled reader-control wait should throw CancellationError.")
        } catch is CancellationError {
            XCTAssertEqual(control.pendingWaiterCountForTesting(), 0)
        }
    }

    func testEnqueueResultDistinguishesBackpressureFromRejectedFrames() throws {
        let queue = EnhancedPresentationFrameQueue(
            capacityBytes: 1_000_000,
            capacityFrames: 1,
            generation: 1
        )
        let first = try makeFrame(time: .zero, interpolated: false)
        let second = try makeFrame(time: CMTime(value: 1, timescale: 120), interpolated: true)

        XCTAssertEqual(
            queue.enqueueResult(contentsOf: [first], generation: 1),
            .enqueued
        )
        XCTAssertEqual(
            queue.enqueueResult(contentsOf: [second], generation: 1),
            .capacityExceeded
        )
        XCTAssertEqual(
            queue.enqueueResult(contentsOf: [second], generation: 2),
            .rejected
        )
    }

    func testCapacityWaitReturnsWhenSpaceWasFreedBeforeRegistration() async throws {
        let queue = EnhancedPresentationFrameQueue(capacityBytes: 1_000_000, capacityFrames: 1, generation: 1)
        let first = try makeFrame(time: .zero, interpolated: false)
        let second = try makeFrame(time: CMTime(value: 1, timescale: 120), interpolated: true)
        let epoch = queue.currentEpoch()
        XCTAssertEqual(queue.enqueue(first, generation: 1, epoch: epoch), .enqueued)
        XCTAssertEqual(queue.enqueue(second, generation: 1, epoch: epoch), .capacityExceeded)
        _ = queue.dequeueNewestDue(at: 1, after: .negativeInfinity, catchesUpInterpolation: true)

        let hasCapacity = try await queue.waitForCapacity(for: second, generation: 1, epoch: epoch)
        XCTAssertTrue(hasCapacity)
        XCTAssertEqual(queue.enqueue(second, generation: 1, epoch: epoch), .enqueued)
    }

    func testCapacityWaitWakesWhenDequeueReleasesFrameCapacity() async throws {
        let queue = EnhancedPresentationFrameQueue(capacityBytes: 1_000_000, capacityFrames: 1, generation: 1)
        let first = try makeFrame(time: .zero, interpolated: false)
        let second = try makeFrame(time: CMTime(value: 1, timescale: 120), interpolated: true)
        let epoch = queue.currentEpoch()
        XCTAssertEqual(queue.enqueue(first, generation: 1, epoch: epoch), .enqueued)
        XCTAssertEqual(queue.enqueue(second, generation: 1, epoch: epoch), .capacityExceeded)

        let waiter = Task { try await queue.waitForCapacity(for: second, generation: 1, epoch: epoch) }
        await waitForCapacityWaiters(1, on: queue)
        XCTAssertEqual(queue.snapshot().capacityWaiterCount, 1)
        _ = queue.dequeueNewestDue(at: 1, after: .negativeInfinity, catchesUpInterpolation: true)

        let hasCapacity = try await waiter.value
        XCTAssertTrue(hasCapacity)
        XCTAssertEqual(queue.pendingCapacityWaiterCountForTesting(), 0)
        XCTAssertEqual(queue.snapshot().capacityWaiterCount, 0)
    }

    func testCapacityWaitWakesWhenOnlyStaleFramesAreDequeued() async throws {
        let queue = EnhancedPresentationFrameQueue(capacityBytes: 1_000_000, capacityFrames: 1, generation: 1)
        let stale = try makeFrame(time: .zero, interpolated: false)
        let next = try makeFrame(time: CMTime(value: 1, timescale: 120), interpolated: true)
        let epoch = queue.currentEpoch()
        XCTAssertEqual(queue.enqueue(stale, generation: 1, epoch: epoch), .enqueued)
        XCTAssertEqual(queue.enqueue(next, generation: 1, epoch: epoch), .capacityExceeded)

        let waiter = Task { try await queue.waitForCapacity(for: next, generation: 1, epoch: epoch) }
        await waitForCapacityWaiters(1, on: queue)
        let selection = queue.dequeueNewestDue(
            at: 0,
            after: CMTime(seconds: 1, preferredTimescale: 600),
            catchesUpInterpolation: true
        )

        XCTAssertNil(selection)
        let hasCapacity = try await waiter.value
        XCTAssertTrue(hasCapacity)
    }

    func testBatchCapacityWaitWakesWhenEnoughFrameSlotsAreFreed() async throws {
        let queue = EnhancedPresentationFrameQueue(capacityBytes: 1_000_000, capacityFrames: 3, generation: 1)
        let frames = try (0..<4).map {
            try makeFrame(time: CMTime(value: Int64($0), timescale: 30), interpolated: false)
        }
        let epoch = queue.currentEpoch()
        XCTAssertEqual(
            queue.enqueueResult(contentsOf: Array(frames.prefix(2)), generation: 1, epoch: epoch),
            .enqueued
        )
        let batch = Array(frames.suffix(2))
        XCTAssertEqual(
            queue.enqueueResult(contentsOf: batch, generation: 1, epoch: epoch),
            .capacityExceeded
        )

        let waiter = Task {
            try await queue.waitForCapacity(for: batch, generation: 1, epoch: epoch)
        }
        await waitForCapacityWaiters(1, on: queue)
        _ = queue.dequeueNewestDue(
            at: 0.04,
            after: .negativeInfinity,
            catchesUpInterpolation: true
        )

        let hasCapacity = try await waiter.value
        XCTAssertTrue(hasCapacity)
        XCTAssertEqual(
            queue.enqueueResult(contentsOf: batch, generation: 1, epoch: epoch),
            .enqueued
        )
        XCTAssertEqual(queue.snapshot().frameCount, 2)
    }

    func testBatchCapacityWaitRejectsBatchThatCanNeverFit() async throws {
        let queue = EnhancedPresentationFrameQueue(capacityBytes: 1_000_000, capacityFrames: 1, generation: 1)
        let frames = try [
            makeFrame(time: .zero, interpolated: false),
            makeFrame(time: CMTime(value: 1, timescale: 30), interpolated: false)
        ]

        do {
            _ = try await queue.waitForCapacity(
                for: frames,
                generation: 1,
                epoch: queue.currentEpoch()
            )
            XCTFail("A batch larger than the queue must not wait forever for capacity.")
        } catch EnhancedPresentationQueueWaitError.frameCannotFit {
            XCTAssertEqual(queue.pendingCapacityWaiterCountForTesting(), 0)
        }
    }

    func testBatchCapacityWaitRejectsBatchThatExceedsByteLimit() async throws {
        let first = try makeFrame(time: .zero, interpolated: false)
        let second = try makeFrame(time: CMTime(value: 1, timescale: 30), interpolated: false)
        let frameBytes = CVPixelBufferGetDataSize(first.buffer)
        let queue = EnhancedPresentationFrameQueue(
            capacityBytes: frameBytes * 2 - 1,
            capacityFrames: 4,
            generation: 1
        )

        do {
            _ = try await queue.waitForCapacity(
                for: [first, second],
                generation: 1,
                epoch: queue.currentEpoch()
            )
            XCTFail("A batch larger than the byte limit must not wait forever for capacity.")
        } catch EnhancedPresentationQueueWaitError.frameCannotFit {
            XCTAssertEqual(queue.pendingCapacityWaiterCountForTesting(), 0)
        }
    }

    func testCapacityWaitHonorsFrameByteLimit() async throws {
        let first = try makeFrame(time: .zero, interpolated: false)
        let next = try makeFrame(time: CMTime(value: 1, timescale: 120), interpolated: true)
        let frameBytes = CVPixelBufferGetDataSize(first.buffer)
        let queue = EnhancedPresentationFrameQueue(capacityBytes: frameBytes, capacityFrames: 4, generation: 1)
        let epoch = queue.currentEpoch()
        XCTAssertEqual(queue.enqueue(first, generation: 1, epoch: epoch), .enqueued)
        XCTAssertEqual(queue.enqueue(next, generation: 1, epoch: epoch), .capacityExceeded)

        let waiter = Task { try await queue.waitForCapacity(for: next, generation: 1, epoch: epoch) }
        await waitForCapacityWaiters(1, on: queue)
        _ = queue.dequeueNewestDue(at: 1, after: .negativeInfinity, catchesUpInterpolation: true)

        let hasCapacity = try await waiter.value
        XCTAssertTrue(hasCapacity)
    }

    func testCapacityWaitIsReleasedByResetEvenWhenGenerationIsUnchanged() async throws {
        let queue = EnhancedPresentationFrameQueue(capacityBytes: 1_000_000, capacityFrames: 1, generation: 1)
        let first = try makeFrame(time: .zero, interpolated: false)
        let next = try makeFrame(time: CMTime(value: 1, timescale: 120), interpolated: true)
        let epoch = queue.currentEpoch()
        XCTAssertEqual(queue.enqueue(first, generation: 1, epoch: epoch), .enqueued)
        let waiter = Task { try await queue.waitForCapacity(for: next, generation: 1, epoch: epoch) }
        await waitForCapacityWaiters(1, on: queue)

        queue.reset(generation: 1)

        let hasCapacity = try await waiter.value
        XCTAssertFalse(hasCapacity)
        let currentEpoch = queue.currentEpoch()
        XCTAssertNotEqual(currentEpoch, epoch)
        XCTAssertEqual(queue.enqueue(next, generation: 1, epoch: currentEpoch), .enqueued)
    }

    func testCapacityWaitCanBeCancelledWithoutQueueActivity() async throws {
        let queue = EnhancedPresentationFrameQueue(capacityBytes: 1_000_000, capacityFrames: 1, generation: 1)
        let first = try makeFrame(time: .zero, interpolated: false)
        let next = try makeFrame(time: CMTime(value: 1, timescale: 120), interpolated: true)
        let epoch = queue.currentEpoch()
        XCTAssertEqual(queue.enqueue(first, generation: 1, epoch: epoch), .enqueued)
        let waiter = Task { try await queue.waitForCapacity(for: next, generation: 1, epoch: epoch) }
        await waitForCapacityWaiters(1, on: queue)

        waiter.cancel()

        do {
            _ = try await waiter.value
            XCTFail("A cancelled capacity waiter should throw CancellationError.")
        } catch is CancellationError {
            XCTAssertEqual(queue.pendingCapacityWaiterCountForTesting(), 0)
        }
    }

    func testCapacityWaitWakesEveryConcurrentWaiter() async throws {
        let queue = EnhancedPresentationFrameQueue(capacityBytes: 1_000_000, capacityFrames: 1, generation: 1)
        let first = try makeFrame(time: .zero, interpolated: false)
        let next = try makeFrame(time: CMTime(value: 1, timescale: 120), interpolated: true)
        let epoch = queue.currentEpoch()
        XCTAssertEqual(queue.enqueue(first, generation: 1, epoch: epoch), .enqueued)
        let firstWaiter = Task { try await queue.waitForCapacity(for: next, generation: 1, epoch: epoch) }
        let secondWaiter = Task { try await queue.waitForCapacity(for: next, generation: 1, epoch: epoch) }
        await waitForCapacityWaiters(2, on: queue)

        _ = queue.dequeueNewestDue(at: 1, after: .negativeInfinity, catchesUpInterpolation: true)

        let firstHasCapacity = try await firstWaiter.value
        let secondHasCapacity = try await secondWaiter.value
        XCTAssertTrue(firstHasCapacity)
        XCTAssertTrue(secondHasCapacity)
        XCTAssertEqual(queue.pendingCapacityWaiterCountForTesting(), 0)
    }

    func testCapacityWaitRejectsFramesThatCanNeverFit() async throws {
        let frame = try makeFrame(time: .zero, interpolated: false)
        let bytes = CVPixelBufferGetDataSize(frame.buffer)
        let queue = EnhancedPresentationFrameQueue(capacityBytes: bytes - 1, capacityFrames: 1, generation: 1)

        do {
            _ = try await queue.waitForCapacity(for: frame, generation: 1, epoch: queue.currentEpoch())
            XCTFail("An oversized frame must not wait forever for capacity.")
        } catch EnhancedPresentationQueueWaitError.frameCannotFit {
            XCTAssertEqual(queue.pendingCapacityWaiterCountForTesting(), 0)
        }
    }

    func testQueueSnapshotSeparatesSamplingStarvationAndLateDrops() throws {
        let queue = EnhancedPresentationFrameQueue(
            capacityBytes: 1_000_000,
            capacityFrames: 8,
            generation: 1
        )
        XCTAssertNil(queue.dequeueNewestDue(
            at: 0,
            after: .negativeInfinity,
            catchesUpInterpolation: true
        ))
        let frames = try [
            makeFrame(time: CMTime(value: 1, timescale: 120), interpolated: true),
            makeFrame(time: CMTime(value: 2, timescale: 120), interpolated: true)
        ]
        XCTAssertTrue(queue.enqueue(contentsOf: frames, generation: 1))
        queue.recordCacheHitGroup(generation: 1, sampledOutFrames: 2)
        _ = queue.dequeueNewestDue(
            at: 1,
            after: .zero,
            catchesUpInterpolation: true
        )

        let snapshot = queue.snapshot(consumeActivity: true)
        XCTAssertEqual(snapshot.starvationCount, 1)
        XCTAssertEqual(snapshot.intentionallySampledOutFrames, 2)
        XCTAssertEqual(snapshot.lateInterpolatedDrops, 1)
        XCTAssertEqual(snapshot.dequeueAttempts, 2)
        XCTAssertEqual(queue.snapshot().starvationCount, 0)
    }

    func testPresentationRecorderExcludesZeroPresentedTime() {
        let recorder = RendererPresentationPerformanceRecorder()
        recorder.record(presentedTime: 0)
        recorder.record(presentedTime: 1.000)
        recorder.record(presentedTime: 1.008)
        recorder.record(presentedTime: 1.017)
        recorder.record(presentedTime: 1.017)
        recorder.record(presentedTime: 1.049)

        let snapshot = recorder.consumeSnapshot()
        XCTAssertEqual(snapshot.presentedFrames, 4)
        XCTAssertEqual(snapshot.droppedPresentations, 1)
        XCTAssertEqual(snapshot.duplicatePresentations, 1)
        XCTAssertEqual(snapshot.intervalSamples, 3)
        let performance = RendererPerformanceAggregate().consumeSnapshot(
            completedGPU: RendererGPUPerformanceSnapshot(completedFrames: 0, totalNanoseconds: 0),
            presentation: snapshot
        )
        XCTAssertEqual(performance.p50PresentationIntervalMilliseconds, 9, accuracy: 0.01)
        XCTAssertEqual(performance.p95PresentationIntervalMilliseconds, 32, accuracy: 0.01)
        XCTAssertEqual(performance.maximumPresentationGapMilliseconds, 32, accuracy: 0.01)
        XCTAssertEqual(performance.presentationIntervalStandardDeviationMilliseconds, 11.09, accuracy: 0.05)
    }

    private func makeFrame(time: CMTime, interpolated: Bool) throws -> VTFrame {
        var buffer: CVPixelBuffer?
        XCTAssertEqual(
            CVPixelBufferCreate(
                kCFAllocatorDefault,
                4,
                4,
                kCVPixelFormatType_32BGRA,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
                &buffer
            ),
            kCVReturnSuccess
        )
        return VTFrame(
            buffer: try XCTUnwrap(buffer),
            presentationTimeStamp: time,
            isInterpolated: interpolated
        )
    }

    private func waitForCapacityWaiters(_ count: Int, on queue: EnhancedPresentationFrameQueue) async {
        for _ in 0..<1_000 {
            if queue.pendingCapacityWaiterCountForTesting() == count { return }
            await Task.yield()
        }
        XCTFail("Expected \(count) capacity waiter(s) to register.")
    }

    @MainActor
    private func waitForCacheChangeWaiters(
        _ count: Int,
        on signal: ProcessedFrameCacheChangeSignal
    ) async {
        for _ in 0..<1_000 {
            if signal.pendingWaiterCountForTesting == count { return }
            await Task.yield()
        }
        XCTFail("Expected \(count) processed-cache change waiter(s) to register.")
    }

    private func waitForReaderControlWaiters(
        _ count: Int,
        on control: EnhancedPresentationReaderControl
    ) async {
        for _ in 0..<1_000 {
            if control.pendingWaiterCountForTesting() == count { return }
            await Task.yield()
        }
        XCTFail("Expected \(count) reader-control waiter(s) to register.")
    }
}
