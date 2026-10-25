import Foundation
import Hummingbird
import MultipartKit
import NIOCore

struct ConvertController {
    let queueManager: QueueManager
    let appConfig: AppConfig
    
    func addRoutes(to router: some RouterMethods<AppRequestContext>) {
        router.get("/convert", use: self.convert)
        router.post("/convert", use: self.convert)
    }
    
    @Sendable func convert(request: Request, context: AppRequestContext) async throws -> Response {
        // Check authentication. Secrets are compared in constant time so the
        // token can't be recovered a byte at a time via response timing.
        let authHeader = request.headers[.authorization]

        func matches(_ secret: String) -> Bool {
            guard let authHeader else { return false }
            return ConstantTime.equals(authHeader, "Bearer \(secret)")
        }

        let isPriority = appConfig.prioritySecret.map(matches) ?? false

        if let uploadSecret = appConfig.uploadSecret {
            guard matches(uploadSecret) || isPriority else {
                throw HTTPError(.unauthorized, message: "invalid or missing authorization")
            }
        }
        
        // Parse query parameters
        let typeString = request.uri.queryParameters[values: "type"].first
        let baselineString = request.uri.queryParameters[values: "baseline"].first
        let fovString = request.uri.queryParameters[values: "fov"].first
        let disparityString = request.uri.queryParameters[values: "disparity"].first
        let halfString = request.uri.queryParameters[values: "half"].first

        // Anaglyph filter colors, chosen separately from the format
        var anaglyphColors = request.uri.queryParameters[values: "colors"].first
            .flatMap { StereoSplitter.AnaglyphVariant(rawValue: String($0)) } ?? .redCyan

        // Resolve the format. A bare colour name as the type is accepted as a
        // shorthand for anaglyph with those colours.
        var stereoType = typeString.flatMap { StereoSplitter.StereoType(rawValue: String($0)) }
        if stereoType == nil, let colorType = typeString.flatMap({ StereoSplitter.AnaglyphVariant(rawValue: String($0)) }) {
            stereoType = .anaglyph
            anaglyphColors = colorType
        }

        var baseline = baselineString.flatMap { Double($0) }
        var fov = fovString.flatMap { Double($0) }
        var disparity = Double(disparityString ?? "0.02") ?? 0.02
        var half = Self.parseBool(halfString.map(String.init))
        var greyscale = true
        if let greyscaleString = request.uri.queryParameters[values: "greyscale"].first {
            greyscale = Self.parseBool(String(greyscaleString))
        }
        // Strip EXIF/GPS/etc. metadata from the output HEIC
        var stripMetadata = Self.parseBool(request.uri.queryParameters[values: "strip"].first.map(String.init))

        // RGB-D depth polarity (which grey level is near) and autostereogram options
        var depthPolarity = request.uri.queryParameters[values: "depth"].first
            .flatMap { StereoSplitter.DepthPolarity(rawValue: String($0)) } ?? .auto
        var eyeSeparation = request.uri.queryParameters[values: "period"].first.flatMap { Int($0) }
        var vergence = request.uri.queryParameters[values: "vergence"].first
            .flatMap { StereoSplitter.Vergence(rawValue: String($0)) } ?? .divergent

        // Validate parameters
        if let baseline = baseline, baseline < 0 {
            throw HTTPError(.badRequest, message: "baseline must be >= 0")
        }

        if let fov = fov, !(fov > 0 && fov < 180) {
            throw HTTPError(.badRequest, message: "fov must be > 0 and < 180")
        }

        guard disparity >= -1 && disparity <= 1 else {
            throw HTTPError(.badRequest, message: "disparity must be >= -1 and <= 1")
        }

        if let eyeSeparation = eyeSeparation, !(8...100_000).contains(eyeSeparation) {
            throw HTTPError(.badRequest, message: "period must be between 8 and 100000")
        }

        // Resolves a form 'type' value, accepting a bare colour name as anaglyph shorthand
        func applyFormType(_ typeStr: String) {
            if let t = StereoSplitter.StereoType(rawValue: typeStr) {
                stereoType = t
            } else if let colorType = StereoSplitter.AnaglyphVariant(rawValue: typeStr) {
                stereoType = .anaglyph
                anaglyphColors = colorType
            }
        }

        let leftData: Data
        var rightData: Data? = nil
        var filename: String? = nil

        // Handle different request types
        if request.method == .post {
            // Decode multipart form data
            let form = try await FormDataDecoder().decode(ConvertForm.self, from: request, context: context)

            // Get image data
            if let left = form.left, let right = form.right {
                leftData = left.data
                rightData = right.data
                // The pair is normally a left/right eye pair, but type=rgbd
                // marks it as color + depth
                if let typeStr = form.type, typeStr != "pair" {
                    applyFormType(typeStr)
                }
            } else if let stereo = form.stereo {
                leftData = stereo.data
                rightData = nil
                filename = stereo.filename
                // Parse type from form
                if let typeStr = form.type, typeStr != "pair" {
                    applyFormType(typeStr)
                }
            } else {
                throw HTTPError(.badRequest, message: "must provide 'stereo' file or both 'left' and 'right' files")
            }
            
            // Parse parameters from form data
            if let baselineStr = form.baseline {
                baseline = Double(baselineStr)
            }
            if let fovStr = form.fov {
                fov = Double(fovStr)
            }
            if let disparityStr = form.disparity {
                disparity = Double(disparityStr) ?? disparity
            }
            if let halfStr = form.half {
                half = Self.parseBool(halfStr)
            }
            if let greyscaleStr = form.greyscale {
                greyscale = Self.parseBool(greyscaleStr)
            }
            if let stripStr = form.strip {
                stripMetadata = Self.parseBool(stripStr)
            }
            if let colorsStr = form.colors, let parsed = StereoSplitter.AnaglyphVariant(rawValue: colorsStr) {
                anaglyphColors = parsed
            }
            if let depthStr = form.depth, let parsed = StereoSplitter.DepthPolarity(rawValue: depthStr) {
                depthPolarity = parsed
            }
            if let periodStr = form.period {
                eyeSeparation = Int(periodStr)
                if let eyeSeparation = eyeSeparation, !(8...100_000).contains(eyeSeparation) {
                    throw HTTPError(.badRequest, message: "period must be between 8 and 100000")
                }
            }
            if let vergenceStr = form.vergence, let parsed = StereoSplitter.Vergence(rawValue: vergenceStr) {
                vergence = parsed
            }
        } else if let urlString = request.uri.queryParameters[values: "url"].first,
           let url = URL(string: String(urlString)) {
            // Handle URL parameter. Only allowlisted hosts can be fetched.
            let downloader = BoundedURLDownloader(maxBytes: appConfig.maxUploadSize, allowedHosts: appConfig.allowedDownloadHosts)
            do {
                leftData = try await downloader.download(from: url)
                filename = url.lastPathComponent
            } catch {
                throw HTTPError(.badRequest, message: "failed to download image from url")
            }
        } else if let leftUrlString = request.uri.queryParameters[values: "leftUrl"].first,
                  let rightUrlString = request.uri.queryParameters[values: "rightUrl"].first,
                  let leftUrl = URL(string: String(leftUrlString)),
                  let rightUrl = URL(string: String(rightUrlString)) {
            // Handle left/right URL parameters. Only allowlisted hosts can be fetched.
            let downloader = BoundedURLDownloader(maxBytes: appConfig.maxUploadSize, allowedHosts: appConfig.allowedDownloadHosts)
            do {
                leftData = try await downloader.download(from: leftUrl)
                rightData = try await downloader.download(from: rightUrl)
            } catch {
                throw HTTPError(.badRequest, message: "failed to download images from urls")
            }
        } else {
            throw HTTPError(.badRequest, message: "invalid request")
        }
        
        // Reject decompression bombs before they reach the pixel-buffer stage.
        do {
            try ImageLimits.ensureWithinLimit(leftData)
            if let rightData {
                try ImageLimits.ensureWithinLimit(rightData)
            }
        } catch {
            throw HTTPError(.contentTooLarge, message: "image dimensions exceed limit")
        }

        // Process the image
        do {
            let spatialData = try await queueManager.enqueue(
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
                isPriority: isPriority
            )
            
            return Response(
                status: .ok,
                headers: [
                    .contentType: "image/heic",
                    .contentLength: String(spatialData.count)
                ],
                body: .init(byteBuffer: ByteBuffer(data: spatialData))
            )
        } catch is QueueManager.QueueError {
            throw HTTPError(.serviceUnavailable, message: "server busy, try again later")
        } catch {
            // The full error is logged by the queue; don't leak internals to the client.
            context.logger.error("conversion failed: \(error)")
            throw HTTPError(.internalServerError, message: "conversion failed")
        }
    }

    private static func parseBool(_ value: String?) -> Bool {
        guard let value = value?.lowercased() else { return false }
        return value == "1" || value == "true" || value == "yes" || value == "on"
    }
}
