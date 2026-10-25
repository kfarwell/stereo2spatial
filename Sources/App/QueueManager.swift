import Foundation
import Logging

actor QueueManager {
    struct QueueItem {
        let id: UUID
        let isPriority: Bool
        let leftData: Data
        let rightData: Data?
        let stereoType: StereoSplitter.StereoType?
        let filename: String?
        let half: Bool
        let greyscale: Bool
        let anaglyphColors: StereoSplitter.AnaglyphVariant
        let depthPolarity: StereoSplitter.DepthPolarity
        let eyeSeparation: Int?
        let vergence: StereoSplitter.Vergence
        let baseline: Double?
        let fov: Double?
        let disparity: Double
        let stripMetadata: Bool
        let continuation: CheckedContinuation<Data, Error>
        let queuedAt: Date
    }

    enum QueueError: Error {
        /// The queue is at capacity; the caller should retry later (HTTP 503).
        case queueFull
    }

    /// Cap on requests waiting in the queue; bounds in-memory buffered image data.
    private let maxQueueDepth = 20

    private var queue: [QueueItem] = []
    private var isProcessing = false
    private let logger = Logger(label: "QueueManager")

    func enqueue(
        leftData: Data,
        rightData: Data? = nil,
        stereoType: StereoSplitter.StereoType?,
        filename: String? = nil,
        half: Bool = false,
        greyscale: Bool = true,
        anaglyphColors: StereoSplitter.AnaglyphVariant = .redCyan,
        depthPolarity: StereoSplitter.DepthPolarity = .auto,
        eyeSeparation: Int? = nil,
        vergence: StereoSplitter.Vergence = .divergent,
        baseline: Double?,
        fov: Double?,
        disparity: Double,
        stripMetadata: Bool = false,
        isPriority: Bool
    ) async throws -> Data {
        return try await withCheckedThrowingContinuation { continuation in
            // Bound the queue so a flood of uploads can't pile unbounded image
            // data into memory while requests wait their turn.
            guard queue.count < maxQueueDepth else {
                continuation.resume(throwing: QueueError.queueFull)
                return
            }

            let item = QueueItem(
                id: UUID(),
                isPriority: isPriority,
                leftData: leftData,
                rightData: rightData,
                stereoType: stereoType,
                filename: filename,
                half: half,
                greyscale: greyscale,
                anaglyphColors: anaglyphColors,
                depthPolarity: depthPolarity,
                eyeSeparation: eyeSeparation,
                vergence: vergence,
                baseline: baseline,
                fov: fov,
                disparity: disparity,
                stripMetadata: stripMetadata,
                continuation: continuation,
                queuedAt: Date()
            )
            
            if isPriority {
                // Insert after other priority items but before regular items
                if let lastPriorityIndex = queue.lastIndex(where: { $0.isPriority }) {
                    queue.insert(item, at: lastPriorityIndex + 1)
                } else {
                    queue.insert(item, at: 0)
                }
            } else {
                queue.append(item)
            }
            
            Task {
                await processQueue()
            }
        }
    }
    
    func getQueuePosition(for id: UUID) -> Int? {
        return queue.firstIndex(where: { $0.id == id })
    }
    
    func getQueueStatus() -> (position: Int, total: Int, processing: Bool) {
        return (position: 0, total: queue.count, processing: isProcessing)
    }
    
    private func processQueue() async {
        guard !isProcessing, let item = queue.first else {
            return
        }
        
        isProcessing = true
        queue.removeFirst()
        
        do {
            logger.info("Processing \(item.id)...")
            
            let leftURL: URL
            let rightURL: URL
            let detectedBaseline: Double?
            let detectedFOV: Double?

            if let rightData = item.rightData, item.stereoType == .rgbd {
                // RGB-D pair: first image is color, second is the depth map
                let result = try StereoSplitter.splitRGBDPair(colorData: item.leftData, depthData: rightData, depthPolarity: item.depthPolarity)
                leftURL = result.leftURL
                rightURL = result.rightURL
                detectedBaseline = nil
                detectedFOV = nil
            } else if let rightData = item.rightData {
                // Direct left/right pair - save to temporary files
                leftURL = URL(fileURLWithPath: NSTemporaryDirectory())
                    .appendingPathComponent("s2s_left_\(item.id.uuidString).jpg")
                rightURL = URL(fileURLWithPath: NSTemporaryDirectory())
                    .appendingPathComponent("s2s_right_\(item.id.uuidString).jpg")

                try item.leftData.write(to: leftURL)
                try rightData.write(to: rightURL)
                detectedBaseline = nil
                detectedFOV = nil
            } else {
                // Split stereo image
                let result = try StereoSplitter.split(data: item.leftData, type: item.stereoType, filename: item.filename, half: item.half, greyscale: item.greyscale, anaglyphColors: item.anaglyphColors, depthPolarity: item.depthPolarity, eyeSeparation: item.eyeSeparation, vergence: item.vergence)
                leftURL = result.leftURL
                rightURL = result.rightURL
                detectedBaseline = result.baseline
                detectedFOV = result.horizontalFOV
            }

            let outputURL = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("s2s_output_\(item.id.uuidString).heic")

            defer {
                try? FileManager.default.removeItem(at: leftURL)
                try? FileManager.default.removeItem(at: rightURL)
                try? FileManager.default.removeItem(at: outputURL)
            }

            // Use provided baseline, or fall back to detected baseline, or default to 64.0
            let rawBaseline = item.baseline ?? detectedBaseline ?? 64.0

            // Use provided fov, or format metadata, or EXIF, or default to 90.0.
            // Calculate from the split left-eye image (not the original upload) so
            // side-by-side composites don't inflate the aspect-ratio term.
            let leftEyeData = (try? Data(contentsOf: leftURL)) ?? item.leftData
            let rawFOV = item.fov ?? detectedFOV ?? FOVCalculator.calculateImageHorizontalFOV(leftEyeData) ?? 90.0

            // Clamp to finite, in-range values: form overrides and metadata-derived
            // values skip the query validation, and a non-finite or huge value traps
            // the Int() conversions in SpatialPhotoConverter.
            let finalBaseline = rawBaseline.isFinite ? min(max(rawBaseline, 0), 2000) : 64.0
            let finalFOV = (rawFOV.isFinite && rawFOV > 0 && rawFOV < 180) ? rawFOV : 90.0
            let finalDisparity = item.disparity.isFinite ? min(max(item.disparity, -1), 1) : 0.02

            let converter = SpatialPhotoConverter(
                leftImageURL: leftURL,
                rightImageURL: rightURL,
                outputImageURL: outputURL,
                baselineInMillimeters: finalBaseline,
                horizontalFOV: finalFOV,
                disparityAdjustment: finalDisparity,
                stripMetadata: item.stripMetadata
            )

            try converter.convert()
            let spatialData = try Data(contentsOf: outputURL)

            logger.info("Successfully processed \(item.id) (baseline: \(finalBaseline)mm, fov: \(finalFOV)°, disparity: \(finalDisparity))")
            item.continuation.resume(returning: spatialData)
        } catch {
            logger.error("Failed to process \(item.id): \(error)")
            item.continuation.resume(throwing: error)
        }
        
        isProcessing = false
        
        // Process next item if available
        await processQueue()
    }
}
