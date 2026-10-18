@preconcurrency import AVFoundation
import Metal
import CoreVideo
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

private final class PendingExportFrame {
    let index: Int
    let surface: TextureFrame
    let command: MTLCommandBuffer
    init(index: Int,surface: TextureFrame,command: MTLCommandBuffer) { self.index=index; self.surface=surface; self.command=command }
    deinit { join() }
    func join() { command.waitUntilCompleted() }
    func complete() throws {
        join()
        guard command.status == .completed else { throw RenderError.metal(command.error?.localizedDescription ?? "GPU export failed") }
    }
}

struct ParallelExportPlan: Sendable, Equatable {
    let ranges: [Range<Int64>]
    static func make(range: Range<Int64>,fps: Int) -> Self {
        let count=ExportTiming.frameCount(durationNs: Int64(range.count),fps: fps)
        guard count>=2 else { return Self(ranges: [range]) }
        let midpoint=count/2
        let boundary=CMTimeConvertScale(CMTime(value: Int64(midpoint),timescale: Int32(fps)),
                                        timescale: 1_000_000_000,method: .roundTowardNegativeInfinity).value
        // Nanosecond rounding can otherwise make each half round outward and add
        // one frame. Select the nearest exact partition whose child counts sum to
        // the serial grid count.
        for delta: Int64 in [0,-1,1,-2,2,-3,3,-4,4] {
            let split=range.lowerBound+boundary+delta
            guard split>range.lowerBound,split<range.upperBound else { continue }
            let left=range.lowerBound..<split,right=split..<range.upperBound
            if ExportTiming.frameCount(durationNs: Int64(left.count),fps: fps)
                + ExportTiming.frameCount(durationNs: Int64(right.count),fps: fps) == count {
                return Self(ranges: [left,right])
            }
        }
        return Self(ranges: [range])
    }
    /// Temporal render effects need the same bounded history at a parallel
    /// segment boundary that they would have received in a serial export.
    func prerollTimestamps(for segment: Int,fps: Int,historyFrames: Int) -> [Int64] {
        guard ranges.indices.contains(segment),segment>0,historyFrames>0 else { return [] }
        let precedingCount=ranges[..<segment].reduce(0) {
            $0+ExportTiming.frameCount(durationNs: Int64($1.count),fps: fps)
        }
        let first=max(0,precedingCount-historyFrames)
        return (first..<precedingCount).map { ranges[0].lowerBound+ExportTiming.offsetNs(index: $0,fps: fps) }
    }
}

private final class ParallelExportProgress: @unchecked Sendable {
    private let lock=NSLock()
    private var values=[0.0,0.0]
    func report(index: Int,value: Double,to progress: @Sendable (Double) -> Void) {
        lock.withLock {
            values[index]=min(1,max(0,value))
            // Serialize concurrent child callbacks and preserve monotonic delivery.
            progress((values[0]+values[1])/2*0.9)
        }
    }
}

/// All mutable state is confined to the video request queue. Only completed
/// diagnostics are read after the pump joins; GPU resources are joined on exit.
private final class CallbackVideoSequence: @unchecked Sendable {
    var profile: ExportVideoDiagnostics
    private let count: Int, fps: Int, depth: Int
    private let variable: Bool
    private let submit: (Int) throws -> PendingExportFrame
    private let append: (CVPixelBuffer,CMTime) throws -> Void
    private let progress: (Int) -> Void
    private var nextIndex=0, processed=0
    private var pending: [PendingExportFrame]=[]
    private var deduplicator=ExactFrameDeduplicator()
    private var idleStart=ProcessInfo.processInfo.systemUptime
    var finished: Bool { processed == count }
    init(count: Int,fps: Int,depth: Int,variable: Bool,profile: ExportVideoDiagnostics,
         submit: @escaping (Int) throws -> PendingExportFrame,
         append: @escaping (CVPixelBuffer,CMTime) throws -> Void,progress: @escaping (Int) -> Void) {
        self.count=count; self.fps=fps; self.depth=depth; self.variable=variable
        self.profile=profile; self.submit=submit; self.append=append; self.progress=progress
    }
    func next() throws -> PendingExportFrame? {
        profile.writerReadySeconds+=ProcessInfo.processInfo.systemUptime-idleStart
        while pending.count<depth,nextIndex<count {
            let start=ProcessInfo.processInfo.systemUptime
            pending.append(try autoreleasepool { try submit(nextIndex) })
            profile.cpuRenderSeconds+=ProcessInfo.processInfo.systemUptime-start
            profile.renderedFrames+=1; profile.peakPendingFrames=max(profile.peakPendingFrames,pending.count)
            nextIndex+=1
        }
        return pending.isEmpty ? nil : pending.removeFirst()
    }
    func consume(_ frame: PendingExportFrame) throws {
        // Even an append/cancellation failure cannot release an in-flight surface.
        defer { frame.join() }
        try Task.checkCancellation()
        let wait=ProcessInfo.processInfo.systemUptime
        try frame.complete()
        profile.gpuWaitSeconds+=ProcessInfo.processInfo.systemUptime-wait
        let gpu=frame.command.gpuEndTime-frame.command.gpuStartTime
        if gpu.isFinite,gpu>0 { profile.gpuExecutionSeconds+=gpu; profile.gpuTimedFrames+=1 }
        let shouldAppend = try !variable || deduplicator.shouldAppend(frame.surface.pixelBuffer,isLast: frame.index==count-1)
        if shouldAppend {
            let start=ProcessInfo.processInfo.systemUptime
            try append(frame.surface.pixelBuffer,CMTime(value: Int64(frame.index),timescale: Int32(fps)))
            profile.appendSeconds+=ProcessInfo.processInfo.systemUptime-start; profile.encodedFrames+=1
        }
        processed+=1; progress(frame.index)
        idleStart=ProcessInfo.processInfo.systemUptime
    }
    func join() { for frame in pending { frame.join() }; pending.removeAll() }
}

public final class Exporter: @unchecked Sendable {
    private static let scheduler = ExportScheduler()
    private let project: any RenderProjectSource
    private let settings: ExportSettings
    private let destination: URL
    private let videoPipelineDepth: Int
    private let callbackVideo: Bool
    private let temporalPrerollNs: [Int64]
    private let lock = NSLock()
    private var running = false
    private var completedMetrics: ExportMetrics?
    private var completedOutputs: [URL] = []
    private var completedEncodedVideoFrames: Int?
    private var speechReports: [SpeechEnhancementReport] = []
    private var completedVideoDiagnostics: [ExportVideoDiagnostics] = []
    var videoDiagnostics: [ExportVideoDiagnostics] { lock.withLock { completedVideoDiagnostics } }
    public var speechEnhancementReports: [SpeechEnhancementReport] { lock.withLock { speechReports } }
    public var metrics: ExportMetrics? { lock.withLock { completedMetrics } }
    /// Both-codec jobs return the H.264 URL from run and list both completed files here.
    public var outputURLs: [URL] { lock.withLock { completedOutputs } }
    /// Actual catalog settings, including normalization of older sheet/saved presets.
    public var effectiveSettings: ExportSettings { settings }
    /// Actual submitted video samples; metrics.frames still counts rendered grid
    /// evaluations. Both sums its two files; GIF has no encoded video track.
    public var encodedVideoFrames: Int? { lock.withLock { completedEncodedVideoFrames } }
    /// Upper bound on rendered frames retained by the writer pipeline. Low-memory
    /// exports additionally reduce decoder and compositor caches.
    public var maxInFlightFrames: Int { videoPipelineDepth }
    public convenience init(project: any RenderProjectSource, settings: ExportSettings, destination: URL) throws {
        try self.init(project: project,settings: settings,destination: destination,videoPipelineDepth: 2)
    }
    // Depth 1 retains the serial baseline for matched host profiling. The public
    // path bounds overlap to two frames; no unbounded render-ahead queue.
    init(project: any RenderProjectSource, settings: ExportSettings, destination: URL,videoPipelineDepth: Int,callbackVideo: Bool = true,
         temporalPrerollNs: [Int64] = []) throws {
        self.callbackVideo=callbackVideo
        self.temporalPrerollNs=temporalPrerollNs
        guard (1...2).contains(videoPipelineDepth) else { throw RenderError.invalidSettings("Invalid export pipeline depth") }
        self.videoPipelineDepth=videoPipelineDepth
        self.project = try project.renderSnapshot()
        guard settings.fps > 0, settings.outputHeight > 0 else { throw RenderError.invalidSettings("Export dimensions and frame rate must be positive") }
        self.settings = settings.closestValidPreset(); self.destination = destination
        _ = try self.settings.validatedRange(duration: self.project.durationNs)
        guard destination.isFileURL else { throw RenderError.invalidSettings("Export destination must be a local file") }
    }
    public func run(progress: @Sendable @escaping (Double) -> Void) async throws -> URL {
        try await run(progress: progress,status: { _ in })
    }
    /// Status callbacks may run off MainActor; waiting cancellation creates no file.
    public func run(progress: @Sendable @escaping (Double) -> Void,
                    status: @Sendable @escaping (ExportPhase) -> Void) async throws -> URL {
        guard lock.withLock({
            if running { return false }
            running=true; completedMetrics=nil; completedOutputs=[]; completedEncodedVideoFrames=nil; speechReports=[]; completedVideoDiagnostics=[]
            return true
        }) else { throw RenderError.write("This exporter is already running") }
        defer { lock.withLock { running = false } }
        do {
            let result = try await Self.scheduler.run(waiting: { status(.waiting) }) {
                status(.preparing)
                let result = try await self.renderInSlot { value in
                    if value == 0 { status(.rendering) }
                    progress(value)
                }
                status(.completed)
                return result
            }
            return result
        } catch {
            if error is CancellationError { status(.cancelled) }
            else { status(.failed(error.localizedDescription)) }
            throw error
        }
    }
    // Both children inherit their parent's global slot; reacquiring would deadlock.
    private func renderInSlot(progress: @Sendable @escaping (Double) -> Void) async throws -> URL {
        try Task.checkCancellation()
        let startTime = ProcessInfo.processInfo.systemUptime
        if settings.codec == .both { return try await runBoth(startTime: startTime, progress: progress) }
        let range = try settings.validatedRange(duration: project.durationNs)
        let parallelPlan=ParallelExportPlan.make(range: range,fps: settings.fps)
        if settings.parallelSegments,settings.format != .gif,parallelPlan.ranges.count==2 {
            return try await runParallelSegments(plan: parallelPlan,startTime: startTime,progress: progress)
        }
        let first = try project.frame(atNs: range.lowerBound)
        let size = try settings.outputSize(canvasWidth: first.canvas_w, canvasHeight: first.canvas_h)
        let width = size.width, height = size.height
        let count = ExportTiming.frameCount(durationNs: Int64(range.count),fps: settings.fps)
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw RenderError.write("Destination already exists; choose a new filename") }
        let partial = destination.deletingLastPathComponent().appendingPathComponent(".yapcam-export-\(UUID().uuidString).\(settings.format.rawValue)")
        defer { if FileManager.default.fileExists(atPath: partial.path) { try? FileManager.default.removeItem(at: partial) } }
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { throw RenderError.metal("Metal unavailable") }
        let compositor = try FrameCompositor(device: device, project: project, framesPerSecond: settings.fps,
                                             screenQuality: settings.screenQuality,
                                             hardwareDecodingEnabled: settings.hardwareDecodingEnabled,lowMemory: settings.lowMemory)
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(nil, nil, device, [kCVMetalTextureUsage as String: MTLTextureUsage([.shaderRead,.renderTarget]).rawValue] as CFDictionary, &cache) == kCVReturnSuccess, let cache else { throw RenderError.metal("Export texture cache unavailable") }
        progress(0)
        if settings.format == .gif {
            try await writeGIF(partial, range: range, count: count, width: width, height: height, compositor: compositor, queue: queue, cache: cache, progress: progress)
        } else {
            try await writeVideo(partial, range: range, count: count, width: width, height: height, compositor: compositor, queue: queue, cache: cache, progress: progress)
        }
        try Task.checkCancellation()
        // Same-directory move is atomic and never exposes a partial export as the final file.
        try FileManager.default.moveItem(at: partial, to: destination)
        lock.withLock { completedMetrics = ExportMetrics(frames: count, elapsedSeconds: ProcessInfo.processInfo.systemUptime - startTime, mediaSeconds: Double(range.count)/1e9) }
        lock.withLock { completedOutputs = [destination] }
        progress(1)
        return destination
    }
    private func runParallelSegments(plan: ParallelExportPlan,startTime: Double,
                                     progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw RenderError.write("Destination already exists; choose a new filename")
        }
        let directory=destination.deletingLastPathComponent().appendingPathComponent(".yapcam-parallel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory,withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let progressState=ParallelExportProgress()
        let children: [Exporter] = try plan.ranges.enumerated().map { index,range in
            var options=settings
            options.rangeStartNs=range.lowerBound; options.rangeEndNs=range.upperBound
            options.parallelSegments=false
            return try Exporter(project: project,settings: options,
                                destination: directory.appendingPathComponent("segment-\(index).\(settings.format.rawValue)"),
                                videoPipelineDepth: videoPipelineDepth,callbackVideo: callbackVideo,
                                temporalPrerollNs: plan.prerollTimestamps(for: index,fps: settings.fps,historyFrames: 5))
        }
        try await withThrowingTaskGroup(of: Int.self) { group in
            for index in children.indices {
                group.addTask {
                    _ = try await children[index].renderInSlot { value in
                        progressState.report(index: index,value: value,to: progress)
                    }
                    return index
                }
            }
            while try await group.next() != nil { }
        }
        try Task.checkCancellation()
        let partial=directory.appendingPathComponent("joined.\(settings.format.rawValue)")
        try await Self.joinEncodedSegments(children.map(\.destination),to: partial,format: settings.format)
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: partial,to: destination)
        let range=try settings.validatedRange(duration: project.durationNs)
        lock.withLock {
            completedOutputs=[destination]
            completedEncodedVideoFrames=children.reduce(0) { $0+($1.encodedVideoFrames ?? 0) }
            completedVideoDiagnostics=children.flatMap(\.videoDiagnostics)
            speechReports=children.flatMap(\.speechEnhancementReports)
            completedMetrics=ExportMetrics(frames: children.reduce(0) { $0+($1.metrics?.frames ?? 0) },
                                           elapsedSeconds: ProcessInfo.processInfo.systemUptime-startTime,
                                           mediaSeconds: Double(range.count)/1e9)
        }
        progress(1)
        return destination
    }
    private static func joinEncodedSegments(_ urls: [URL],to destination: URL,format: ExportSettings.Format) async throws {
        let composition=AVMutableComposition()
        var videoDestination: AVMutableCompositionTrack?
        var audioDestination: AVMutableCompositionTrack?
        var cursor=CMTime.zero
        for url in urls {
            try Task.checkCancellation()
            let asset=AVURLAsset(url: url)
            let duration=try await asset.load(.duration)
            if let source=try await asset.loadTracks(withMediaType: .video).first {
                if videoDestination == nil {
                    videoDestination=composition.addMutableTrack(withMediaType: .video,preferredTrackID: kCMPersistentTrackID_Invalid)
                    videoDestination?.preferredTransform=try await source.load(.preferredTransform)
                }
                try videoDestination?.insertTimeRange(try await source.load(.timeRange),of: source,at: cursor)
            }
            if let source=try await asset.loadTracks(withMediaType: .audio).first {
                if audioDestination == nil {
                    audioDestination=composition.addMutableTrack(withMediaType: .audio,preferredTrackID: kCMPersistentTrackID_Invalid)
                }
                try audioDestination?.insertTimeRange(try await source.load(.timeRange),of: source,at: cursor)
            }
            cursor=cursor+duration
        }
        guard videoDestination != nil,
              let session=AVAssetExportSession(asset: composition,presetName: AVAssetExportPresetPassthrough) else {
            throw RenderError.write("Cannot join parallel export segments")
        }
        let fileType: AVFileType = format == .mp4 ? .mp4 : .mov
        guard session.supportedFileTypes.contains(fileType) else {
            throw RenderError.write("Parallel export segments cannot be joined in this container")
        }
        session.outputURL=destination; session.outputFileType=fileType
        await withTaskCancellationHandler {
            await session.export()
        } onCancel: {
            session.cancelExport()
        }
        try Task.checkCancellation()
        guard session.status == .completed else {
            throw RenderError.write(session.error?.localizedDescription ?? "Parallel segment join failed")
        }
    }
    private func runBoth(startTime: Double, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        let companion = settings.destinations(for: destination)[1]
        guard !FileManager.default.fileExists(atPath: destination.path), !FileManager.default.fileExists(atPath: companion.path) else { throw RenderError.write("An export destination already exists") }
        let directory = destination.deletingLastPathComponent().appendingPathComponent(".yapcam-pair-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory,withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        var children: [Exporter] = []
        for (i,codec) in [ExportSettings.Codec.h264,.hevc].enumerated() {
            var options = settings; options.codec = codec
            let child = try Exporter(project: project,settings: options,destination: directory.appendingPathComponent("\(i).\(settings.format.rawValue)"),videoPipelineDepth: videoPipelineDepth,callbackVideo: callbackVideo)
            _ = try await child.renderInSlot { value in progress((Double(i)+value)/2) }
            children.append(child)
        }
        try Task.checkCancellation()
        let duration = try settings.validatedRange(duration: project.durationNs)
        try ExportPublication.publish([(children[0].destination,destination),(children[1].destination,companion)])
        lock.withLock {
            completedOutputs = [destination,companion]
            completedEncodedVideoFrames=children.reduce(0) { $0+($1.encodedVideoFrames ?? 0) }
            completedVideoDiagnostics=children.flatMap(\.videoDiagnostics)
            completedMetrics = ExportMetrics(frames: children.reduce(0) { $0+($1.metrics?.frames ?? 0) },elapsedSeconds: ProcessInfo.processInfo.systemUptime-startTime,mediaSeconds: Double(duration.count)/1e9)
        }
        progress(1); return destination
    }
    private func makePool(width: Int, height: Int) throws -> CVPixelBufferPool {
        var pool: CVPixelBufferPool?
        let attributes: [String: Any] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height, kCVPixelBufferIOSurfacePropertiesKey as String: [:], kCVPixelBufferMetalCompatibilityKey as String: true]
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess, let pool else { throw RenderError.metal("Cannot allocate export pixel pool") }
        return pool
    }
    private func render(index: Int, range: Range<Int64>, pool: CVPixelBufferPool, compositor: FrameCompositor, queue: MTLCommandQueue, cache: CVMetalTextureCache) throws -> CVPixelBuffer {
        let frame=try submitRender(index: index,range: range,pool: pool,compositor: compositor,queue: queue,cache: cache)
        try frame.complete()
        return frame.surface.pixelBuffer
    }
    private func submitRender(index: Int, range: Range<Int64>, pool: CVPixelBufferPool, compositor: FrameCompositor, queue: MTLCommandQueue, cache: CVMetalTextureCache) throws -> PendingExportFrame {
        let offset = ExportTiming.offsetNs(index: index,fps: settings.fps)
        let timestamp = range.lowerBound + offset
        return try submitRender(index: index,timestampNs: min(timestamp,range.upperBound-1),pool: pool,compositor: compositor,queue: queue,cache: cache)
    }
    private func submitRender(index: Int,timestampNs: Int64,pool: CVPixelBufferPool,compositor: FrameCompositor,
                              queue: MTLCommandQueue,cache: CVMetalTextureCache) throws -> PendingExportFrame {
        let frame = try project.frame(atNs: timestampNs)
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { throw RenderError.metal("Cannot allocate export frame") }
        let target = try TextureFrame(buffer: buffer, cache: cache, time: .zero, usage: [.shaderRead,.renderTarget])
        guard let cb = queue.makeCommandBuffer() else { throw RenderError.metal("Cannot create export command buffer") }
        try compositor.encode(frame, to: target.texture, in: cb)
        let pending=PendingExportFrame(index: index,surface: target,command: cb)
        cb.commit()
        return pending
    }
    private func ready(_ input: AVAssetWriterInput, writer: AVAssetWriter) async throws {
        let deadline=ProcessInfo.processInfo.systemUptime+30
        while !input.isReadyForMoreMediaData {
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime<deadline else { throw RenderError.write("Timed out waiting for the \(input.mediaType.rawValue) encoder") }
            guard writer.status == .writing else { throw RenderError.write(writer.error?.localizedDescription ?? "Writer stopped") }
            try await Task.sleep(for: .milliseconds(2))
        }
    }
    private func writeVideo(_ url: URL, range: Range<Int64>, count: Int, width: Int, height: Int, compositor: FrameCompositor, queue: MTLCommandQueue, cache: CVMetalTextureCache, progress: @escaping @Sendable (Double) -> Void) async throws {
        let profileStart=ProcessInfo.processInfo.systemUptime
        var profile=ExportVideoDiagnostics(pipelineDepth: videoPipelineDepth)
        profile.writerReadinessMode=callbackVideo ? "callback" : "poll_2ms"
        let writer = try AVAssetWriter(outputURL: url, fileType: settings.format == .mp4 ? .mp4 : .mov)
        defer { if writer.status != .completed { writer.cancelWriting() } }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: videoOutputSettings(for: settings, width: width, height: height))
        video.expectsMediaDataInRealTime = false
        guard writer.canAdd(video) else { throw RenderError.write("Requested video codec is unavailable") }
        writer.add(video)
        let pool = try makePool(width: width, height: height)
        // Parallel child two reconstructs the five preceding evaluations so
        // six-frame smoothing is byte-for-byte continuous across the join.
        for (index,timestamp) in temporalPrerollNs.enumerated() {
            try Task.checkCancellation()
            let warm=try autoreleasepool {
                try submitRender(index: -(temporalPrerollNs.count-index),timestampNs: timestamp,pool: pool,
                                 compositor: compositor,queue: queue,cache: cache)
            }
            try warm.complete()
        }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        // Microphone channel conversion can prepare media even with DSP disabled.
        let preparationWeight=settings.includeAudio ? 0.15 : 0
        let audioStart=ProcessInfo.processInfo.systemUptime
        let timeline: AudioTimeline?
        if settings.includeAudio {
            timeline=try await AudioTimeline.prepare(project: project,range: range,speechEnhancement: settings.speechEnhancement) { value in progress(value*preparationWeight) }
        } else { timeline=nil }
        profile.audioPreparationSeconds=ProcessInfo.processInfo.systemUptime-audioStart
        // Native audio readers can reopen URLs after creation; retain all temporary media until joined.
        defer { withExtendedLifetime(timeline) {} }
        lock.withLock { speechReports=timeline?.speechReports ?? [] }
        let audioReader = try timeline?.reader(rangeDuration: Int64(range.count))
        defer { audioReader?.0.cancelReading() }
        var audio: AVAssetWriterInput?
        if audioReader != nil {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000])
            input.expectsMediaDataInRealTime = false
            guard writer.canAdd(input) else { throw RenderError.write("AAC audio encoding unavailable") }
            writer.add(input); audio = input
        }
        guard writer.startWriting() else { throw RenderError.write(writer.error?.localizedDescription ?? "Cannot start writer") }
        writer.startSession(atSourceTime: .zero)
        let context = audioReader.flatMap { pair in audio.map { AudioPumpContext(reader: pair.0,output: pair.1,input: $0,writer: writer) } }
        // Each input advances whenever it is ready. Feeding only up to the current
        // video PTS can deadlock the writer's muxer at an interleave/segment boundary.
        let audioTask = context.map { context in
            Task.detached(priority: .userInitiated) { [self] in
                do { try await pumpAudio(context) }
                catch { context.writer.cancelWriting(); throw error }
            }
        }
        let cancellation=ExportCancellation(writer: writer,reader: audioReader?.0,pump: audioTask)
        var deduplicator=ExactFrameDeduplicator(), encodedFrames=0
        var pending: [PendingExportFrame]=[]
        // Cancellation/failure must join every committed GPU command before its
        // IOSurface or compositor scratch resources can be released.
        defer { for frame in pending { frame.join() } }
        try await withTaskCancellationHandler {
            do {
                func append(_ frame: PendingExportFrame) async throws {
                    let readyStart=ProcessInfo.processInfo.systemUptime
                    try await ready(video,writer: writer)
                    profile.writerReadySeconds+=ProcessInfo.processInfo.systemUptime-readyStart
                    let waitStart=ProcessInfo.processInfo.systemUptime
                    try frame.complete()
                    profile.gpuWaitSeconds+=ProcessInfo.processInfo.systemUptime-waitStart
                    let gpu=frame.command.gpuEndTime-frame.command.gpuStartTime
                    if gpu.isFinite,gpu>0 { profile.gpuExecutionSeconds+=gpu; profile.gpuTimedFrames+=1 }
                    try Task.checkCancellation()
                    let shouldAppend: Bool
                    if settings.variableFrameRate { shouldAppend=try deduplicator.shouldAppend(frame.surface.pixelBuffer,isLast: frame.index==count-1) }
                    else { shouldAppend=true }
                    if shouldAppend {
                        let appendStart=ProcessInfo.processInfo.systemUptime
                        guard adaptor.append(frame.surface.pixelBuffer,withPresentationTime: CMTime(value: Int64(frame.index),timescale: Int32(settings.fps))) else {
                            throw RenderError.write(writer.error?.localizedDescription ?? "Cannot append video")
                        }
                        profile.appendSeconds+=ProcessInfo.processInfo.systemUptime-appendStart
                        encodedFrames+=1
                    }
                    progress(preparationWeight+Double(frame.index+1)/Double(count)*(0.95-preparationWeight))
                }
                if callbackVideo {
                    let sequence=CallbackVideoSequence(count: count,fps: settings.fps,depth: videoPipelineDepth,variable: settings.variableFrameRate,profile: profile,
                        submit: { [self] index in try submitRender(index: index,range: range,pool: pool,compositor: compositor,queue: queue,cache: cache) },
                        append: { buffer,time in
                            guard adaptor.append(buffer,withPresentationTime: time) else { throw RenderError.write(writer.error?.localizedDescription ?? "Cannot append video") }
                        },progress: { index in progress(preparationWeight+Double(index+1)/Double(count)*(0.95-preparationWeight)) })
                    defer { sequence.join() }
                    let pump=MediaInputPump<PendingExportFrame>(name: "video",
                        request: { queue,callback in video.requestMediaDataWhenReady(on: queue,using: callback) },
                        ready: { sequence.finished || video.isReadyForMoreMediaData },
                        read: {
                            guard writer.status == .writing else { throw RenderError.write(writer.error?.localizedDescription ?? "Video writer stopped") }
                            return try sequence.next()
                        },append: { try sequence.consume($0) },end: { video.markAsFinished() },stop: {},cancelSource: { writer.cancelWriting() })
                    try await pump.run()
                    profile=sequence.profile; encodedFrames=profile.encodedFrames
                } else {
                for index in 0..<count {
                    try Task.checkCancellation()
                    let readyStart=ProcessInfo.processInfo.systemUptime
                    try await ready(video, writer: writer)
                    profile.writerReadySeconds+=ProcessInfo.processInfo.systemUptime-readyStart
                    let renderStart=ProcessInfo.processInfo.systemUptime
                    pending.append(try autoreleasepool { try submitRender(index: index,range: range,pool: pool,compositor: compositor,queue: queue,cache: cache) })
                    profile.peakPendingFrames=max(profile.peakPendingFrames,pending.count)
                    profile.cpuRenderSeconds+=ProcessInfo.processInfo.systemUptime-renderStart
                    profile.renderedFrames+=1
                    if pending.count>=videoPipelineDepth {
                        try await append(pending[0]); pending.removeFirst()
                    }
                }
                while !pending.isEmpty { try await append(pending[0]); pending.removeFirst() }
                video.markAsFinished()
                }
                try await audioTask?.value
                writer.endSession(atSourceTime: CMTime(value: Int64(count), timescale: Int32(settings.fps)))
                let finishStart=ProcessInfo.processInfo.systemUptime
                await writer.finishWriting()
                profile.finishSeconds=ProcessInfo.processInfo.systemUptime-finishStart
                try Task.checkCancellation()
                guard writer.status == .completed else { throw RenderError.write(writer.error?.localizedDescription ?? "Export did not finish") }
            } catch {
                let original=error
                audioTask?.cancel(); writer.cancelWriting(); audioReader?.0.cancelReading()
                // Join the pump before deleting any files or releasing its media sources.
                var audioFailure: Error?
                do { try await audioTask?.value } catch { if !(error is CancellationError) { audioFailure=error } }
                try Task.checkCancellation()
                throw audioFailure ?? original
            }
        } onCancel: { cancellation.cancel() }
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        let videos = try await asset.loadTracks(withMediaType: .video), audios = try await asset.loadTracks(withMediaType: .audio)
        guard videos.count == 1, audios.count == (audio == nil ? 0 : 1), abs(duration.seconds - Double(range.count)/1e9) <= 1 / Double(settings.fps) + 0.000_001 else { throw RenderError.verification("Export duration or track count differs from the requested timeline") }
        let size = try await videos[0].load(.naturalSize)
        guard Int(size.width) == width, Int(size.height) == height else { throw RenderError.verification("Export dimensions differ from settings") }
        profile.encodedFrames=encodedFrames; profile.wallSeconds=ProcessInfo.processInfo.systemUptime-profileStart
        let completed=profile
        lock.withLock { completedEncodedVideoFrames=encodedFrames; completedVideoDiagnostics.append(completed) }
    }
    private func pumpAudio(_ context: AudioPumpContext) async throws {
        let pump=MediaInputPump<CMSampleBuffer>(
            request: { queue,callback in context.input.requestMediaDataWhenReady(on: queue,using: callback) },
            ready: { context.input.isReadyForMoreMediaData },
            read: {
                guard context.writer.status == .writing else { throw RenderError.write(context.writer.error?.localizedDescription ?? "Writer stopped") }
                return context.output.copyNextSampleBuffer()
            },
            append: { sample in guard context.input.append(sample) else { throw RenderError.write(context.writer.error?.localizedDescription ?? "Cannot append audio") } },
            end: {
                guard context.reader.status == .completed else { throw RenderError.decode(context.reader.error.map { "Audio reader: \($0 as NSError)" } ?? "Audio reader stopped before completion") }
                context.input.markAsFinished()
            },
            // markAsFinished ends requests; failures cancel the owning writer.
            stop: {},
            cancelSource: { context.reader.cancelReading() })
        try await pump.run()
    }
    private func writeGIF(_ url: URL, range: Range<Int64>, count: Int, width: Int, height: Int, compositor: FrameCompositor, queue: MTLCommandQueue, cache: CVMetalTextureCache, progress: @Sendable (Double) -> Void) async throws {
        let destination = try GIFFrameDestination(url: url,count: count,disableLoop: settings.gifDisableLoop,loopCount: settings.gifLoopCount)
        let context = CIContext(mtlDevice: compositor.device)
        let colors = CGColorSpace(name: CGColorSpace.sRGB)!
        let pool = try makePool(width: width, height: height)
        func frame(_ index: Int) throws -> CGImage {
            let buffer = try render(index: index, range: range, pool: pool, compositor: compositor, queue: queue, cache: cache)
            let image = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: colors])
            guard let cg = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: colors) else { throw RenderError.write("Cannot convert GIF frame") }
            return cg
        }
        let palette: GIFPalette
        if settings.gifHighQuality {
            var histogram = GIFPaletteHistogram()
            for index in 0..<count {
                try Task.checkCancellation()
                try autoreleasepool { try histogram.add(frame(index)) }
                progress(Double(index+1)/Double(count)*0.35)
            }
            palette = try histogram.palette()
        } else { palette = GIFPalette.fast() }
        // GIF delays are integral centiseconds. Distribute rounding error across frames
        // so total timing remains correct instead of losing time on every frame.
        for index in 0..<count {
            try Task.checkCancellation()
            let delay = ExportTiming.gifDelay(index: index,count: count,durationNs: Int64(range.count))
            try autoreleasepool {
                let cg = try palette.indexed(frame(index))
                destination.add(cg, delay: delay)
            }
            let initial = settings.gifHighQuality ? 0.35 : 0.0
            progress(initial+Double(index+1)/Double(count)*(0.95-initial))
        }
        let source = try destination.finish()
        var duration = 0.0
        for index in 0..<count {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any], let gif = properties[kCGImagePropertyGIFDictionary] as? [CFString: Any], let delay = (gif[kCGImagePropertyGIFUnclampedDelayTime] ?? gif[kCGImagePropertyGIFDelayTime]) as? Double else { throw RenderError.verification("GIF frame delay missing") }
            duration += delay
        }
        guard abs(duration - Double(range.count)/1e9) <= 1/Double(settings.fps)+0.000_001 else { throw RenderError.verification("GIF timing differs from requested duration") }
    }
}

/// The public encoder preference is translated at the AVAssetWriter boundary.
/// `false` is Apple's supported request for a VideoToolbox software encoder;
/// decoding uses the independent AVAssetReader preference in FrameSource.
func videoOutputSettings(for settings: ExportSettings, width: Int, height: Int) -> [String: Any] {
    let compression: [String: Any] = [
        AVVideoAverageBitRateKey: settings.videoBitrate(width: width, height: height),
        AVVideoExpectedSourceFrameRateKey: settings.fps,
        AVVideoMaxKeyFrameIntervalKey: settings.fps * 2,
        AVVideoAllowFrameReorderingKey: false,
    ]
    return [
        AVVideoCodecKey: settings.codec == .h264 ? AVVideoCodecType.h264 : .hevc,
        AVVideoWidthKey: width,
        AVVideoHeightKey: height,
        AVVideoEncoderSpecificationKey: [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder as String: settings.hardwareEncodingEnabled,
        ],
        AVVideoCompressionPropertiesKey: compression,
        AVVideoColorPropertiesKey: [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: kCVImageBufferTransferFunction_sRGB as String,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ],
    ]
}

private final class AudioPumpContext: @unchecked Sendable {
    let reader: AVAssetReader
    let output: AVAssetReaderAudioMixOutput
    let input: AVAssetWriterInput
    let writer: AVAssetWriter
    init(reader: AVAssetReader,output: AVAssetReaderAudioMixOutput,input: AVAssetWriterInput,writer: AVAssetWriter) { self.reader=reader; self.output=output; self.input=input; self.writer=writer }
}

private final class ExportCancellation: @unchecked Sendable {
    let writer: AVAssetWriter
    let reader: AVAssetReader?
    let pump: Task<Void, Error>?
    init(writer: AVAssetWriter,reader: AVAssetReader?,pump: Task<Void, Error>?) { self.writer=writer; self.reader=reader; self.pump=pump }
    func cancel() { pump?.cancel(); writer.cancelWriting(); reader?.cancelReading() }
}
