import CoreGraphics
import Foundation
import ImageIO
import Logging
import UniformTypeIdentifiers

/// Splits stereo images (MPO, JPS, PNS, VR photo, stereo HEIC, wigglegram GIF,
/// anaglyph, RGB-D, or standard SBS) into separate left/right images
struct StereoSplitter {

    enum StereoType: String {
        case lr = "lr" // left-right
        case rl = "rl" // right-left
        case ba = "ba" // below-above
        case ab = "ab" // above-below
        case anaglyph = "anaglyph" // color-multiplexed; colors chosen by AnaglyphVariant
        case rgbd = "rgbd" // color + depth map (DIBR synthesis)
        case autostereogram = "autostereogram" // single-image stereogram (Magic Eye)
    }

    /// Which color channels each eye's filter passes in an anaglyph
    enum AnaglyphVariant: String {
        case redCyan = "red-cyan"
        case redGreen = "red-green"
        case redBlue = "red-blue"
        case greenMagenta = "green-magenta"
        case amberBlue = "amber-blue"

        /// (red, green, blue) weights for the left and right eye filters
        var weights: (left: (r: Double, g: Double, b: Double), right: (r: Double, g: Double, b: Double)) {
            switch self {
            case .redCyan:
                return ((1, 0, 0), (0, 0.5, 0.5))
            case .redGreen:
                return ((1, 0, 0), (0, 1, 0))
            case .redBlue:
                return ((1, 0, 0), (0, 0, 1))
            case .greenMagenta:
                return ((0, 1, 0), (0.5, 0, 0.5))
            case .amberBlue:
                return ((0.5, 0.5, 0), (0, 0, 1))
            }
        }
    }

    /// Which grey level of a depth map is the near plane. `.auto` infers it from
    /// the image composition.
    enum DepthPolarity: String {
        case auto
        case nearWhite = "near-white"
        case farWhite = "far-white"

        /// nil requests inference; true/false forces white = near / white = far
        var whiteIsNear: Bool? {
            switch self {
            case .auto: return nil
            case .nearWhite: return true
            case .farWhite: return false
            }
        }
    }

    /// The vergence an autostereogram was drawn for. Wall-eyed (divergent) is the
    /// standard Magic Eye style, where nearer surfaces use a smaller pattern
    /// separation; cross-eyed inverts that.
    enum Vergence: String {
        case divergent // wall-eyed (default)
        case cross     // cross-eyed
    }

    /// The split left/right images, plus any spatial metadata the source format provided
    struct SplitResult {
        let leftURL: URL
        let rightURL: URL
        /// Stereo baseline in millimeters (from MPO BaselineLength)
        let baseline: Double?
        /// Horizontal field of view in degrees (from VR photo GPano metadata)
        let horizontalFOV: Double?
    }

    /// Splits stereo image data into left and right images
    /// - Parameters:
    ///   - data: The image data to split
    ///   - type: Optional stereo type override. If provided, skips format detection
    ///   - filename: Original filename, used to pick the conventional layout for
    ///     bare .jps/.pns files that carry no stereo metadata
    ///   - half: The input stores each eye at half resolution (half-width for
    ///     side-by-side, half-height for over-under); upscale after splitting
    ///   - greyscale: For anaglyph reconstruction, produce a matched greyscale
    ///     pair (default) instead of each eye's colored filtered channels
    ///   - anaglyphColors: For anaglyph, which filter colors each eye uses
    ///     (default red-cyan)
    ///   - depthPolarity: For RGB-D, which grey level of the depth map is near
    ///     (default infers it from composition)
    ///   - eyeSeparation: For autostereograms, the base pattern period in pixels
    ///     (default auto-detects it from the background)
    ///   - vergence: The vergence an autostereogram was drawn for (default wall-eyed)
    /// - Returns: URLs to temporary files containing left/right images, plus detected metadata
    static func split(
        data: Data,
        type: StereoType? = nil,
        filename: String? = nil,
        half: Bool = false,
        greyscale: Bool = true,
        anaglyphColors: AnaglyphVariant = .redCyan,
        depthPolarity: DepthPolarity = .auto,
        eyeSeparation: Int? = nil,
        vergence: Vergence = .divergent
    ) throws -> SplitResult {
        let logger = Logger(label: "stereo-splitter")
        let lowercasedFilename = filename?.lowercased() ?? ""
        // Honor Leia's half-resolution SBS filename convention
        let half = half || lowercasedFilename.contains("_half_2x1")

        // If type is explicitly provided, skip detection
        if let type = type {
            switch type {
            case .anaglyph:
                logger.info("Using explicit stereo format", metadata: ["format": "anaglyph", "colors": "\(anaglyphColors.rawValue)", "greyscale": "\(greyscale)"])
                return try splitAnaglyph(data, variant: anaglyphColors, greyscale: greyscale)
            case .rgbd:
                logger.info("Using explicit stereo format", metadata: ["format": "RGB-D", "depth": "\(depthPolarity.rawValue)"])
                return try splitRGBD(data, depthPolarity: depthPolarity)
            case .autostereogram:
                logger.info("Using explicit stereo format", metadata: ["format": "autostereogram", "vergence": "\(vergence.rawValue)"])
                return try splitAutostereogram(data, eyeSeparation: eyeSeparation, vergence: vergence)
            default:
                logger.info("Using explicit stereo format", metadata: ["format": "SBS", "layout": "\(type.rawValue)", "half": "\(half)"])
                let (stretchX, stretchY) = sbsStretch(type: type, half: half)
                let (left, right) = try splitSBS(data, type: type, stretchX: stretchX, stretchY: stretchY)
                return SplitResult(leftURL: left, rightURL: right, baseline: nil, horizontalFOV: nil)
            }
        }

        // Detect format and handle accordingly
        if isJPEG(data) {
            // Search for MPF (APP2) or JPS (APP3) markers
            if let (marker, offset) = findJPEGMarker(in: data) {
                switch marker {
                case .mpf:
                    // An MPF marker doesn't guarantee a stereo pair: many phones write
                    // MPF thumbnail entries into ordinary JPEGs. Fall through when the
                    // file doesn't contain two full-size images.
                    if let result = try splitMPO(data, headerOffset: offset) {
                        logger.info("Detected stereo format", metadata: ["format": "MPO"])
                        return result
                    }
                case .jps:
                    logger.info("Detected stereo format", metadata: ["format": "JPS"])
                    return try splitJPS(data, markerOffset: offset, greyscale: greyscale)
                }
            }
            if let xmp = extractXMP(from: data) {
                // Google VR photo: right eye embedded in GImage XMP
                if let result = try splitVRPhoto(data, xmp: xmp) {
                    logger.info("Detected stereo format", metadata: ["format": "VR photo"])
                    return result
                }
                // Leia Image Format: right view embedded in LImage XMP
                if let result = try splitLIF(data, xmp: xmp) {
                    logger.info("Detected stereo format", metadata: ["format": "LIF"])
                    return result
                }
                // Google depth photo (GDepth): synthesize a pair from color + depth
                if let result = try splitGDepth(data, xmp: xmp, depthPolarity: depthPolarity) {
                    logger.info("Detected stereo format", metadata: ["format": "RGB-D", "note": "GDepth XMP"])
                    return result
                }
            }
            // Leia quad ("4V") naming convention: four views in a 2x2 grid,
            // ordered leftmost to rightmost; use the outermost views
            if lowercasedFilename.contains("_2x2") {
                logger.info("Detected stereo format", metadata: ["format": "quad", "note": "_2x2 filename"])
                return try splitQuad(data)
            }
            // Fallback to standard SBS. Bare .jps files are cross-eyed
            // (right image on the left half) by convention.
            let fallbackType: StereoType = lowercasedFilename.hasSuffix(".jps") ? .rl : .lr
            logger.info("Detected stereo format", metadata: ["format": "SBS", "layout": "\(fallbackType.rawValue)", "note": "JPEG fallback"])
            let (stretchX, stretchY) = sbsStretch(type: fallbackType, half: half)
            let (left, right) = try splitSBS(data, type: fallbackType, stretchX: stretchX, stretchY: stretchY)
            return SplitResult(leftURL: left, rightURL: right, baseline: nil, horizontalFOV: nil)

        } else if isPNG(data) {
            // Check for sTER chunk (mode 0: cross-fuse, right image on the left;
            // mode 1: diverging-fuse, left image on the left)
            if let sterMode = findSTERChunk(in: data), sterMode <= 1 {
                let type: StereoType = (sterMode == 0) ? .rl : .lr
                logger.info("Detected stereo format", metadata: ["format": "PNS", "layout": "\(type.rawValue)", "ster_mode": "\(sterMode)"])
                let (left, right) = try splitSBS(data, type: type)
                return SplitResult(leftURL: left, rightURL: right, baseline: nil, horizontalFOV: nil)
            }
            // Fallback to standard SBS. Bare .pns files are cross-eyed by convention.
            let fallbackType: StereoType = lowercasedFilename.hasSuffix(".pns") ? .rl : .lr
            logger.info("Detected stereo format", metadata: ["format": "SBS", "layout": "\(fallbackType.rawValue)", "note": "PNG fallback"])
            let (stretchX, stretchY) = sbsStretch(type: fallbackType, half: half)
            let (left, right) = try splitSBS(data, type: fallbackType, stretchX: stretchX, stretchY: stretchY)
            return SplitResult(leftURL: left, rightURL: right, baseline: nil, horizontalFOV: nil)

        } else if isGIF(data) {
            // Animated GIFs are treated as wigglegrams: assume the sequence pans
            // left-to-right, so the first frame is the left eye and the last the right
            if let result = try splitWigglegram(data) {
                logger.info("Detected stereo format", metadata: ["format": "wigglegram GIF"])
                return result
            }
            // Single-frame GIF: treat as SBS
            logger.info("Detected stereo format", metadata: ["format": "SBS", "layout": "lr", "note": "GIF fallback"])
            let (left, right) = try splitSBS(data, type: .lr)
            return SplitResult(leftURL: left, rightURL: right, baseline: nil, horizontalFOV: nil)

        } else {
            // Any other container ImageIO can read (HEIC/HEIF, TIFF, WebP, ...).
            // Multi-image containers (e.g. existing spatial HEICs) yield their two
            // images directly; single-image containers fall back to an SBS split.
            if let result = try splitMultiImageContainer(data) {
                logger.info("Detected stereo format", metadata: ["format": "multi-image container"])
                return result
            }
            logger.info("Detected stereo format", metadata: ["format": "SBS", "layout": "lr", "note": "container fallback"])
            let (left, right) = try splitSBS(data, type: .lr)
            return SplitResult(leftURL: left, rightURL: right, baseline: nil, horizontalFOV: nil)
        }
    }

    /// Upscale factors that restore full aspect when each eye is stored at half resolution
    private static func sbsStretch(type: StereoType, half: Bool) -> (x: Int, y: Int) {
        guard half else { return (1, 1) }
        switch type {
        case .lr, .rl:
            return (2, 1)
        case .ab, .ba:
            return (1, 2)
        default:
            return (1, 1)
        }
    }

    private static func isGIF(_ data: Data) -> Bool {
        let gifSignature: [UInt8] = [0x47, 0x49, 0x46, 0x38] // GIF8
        return data.count >= 4 && data.prefix(4).elementsEqual(gifSignature)
    }
    
    private enum JPEGMarker {
        case mpf
        case jps
    }
    
    private static func isJPEG(_ data: Data) -> Bool {
        return data.count >= 2 && data[0] == 0xFF && data[1] == 0xD8
    }
    
    private static func isPNG(_ data: Data) -> Bool {
        let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        return data.count >= 8 && data.prefix(8).elementsEqual(pngSignature)
    }
    
    private static func findJPEGMarker(in data: Data) -> (JPEGMarker, Int)? {
        let mpfIdentifier = Data([0x4D, 0x50, 0x46, 0x00]) // MPF\0
        let jpsIdentifier = "_JPSJPS_".data(using: .ascii)! // JPS identifier
        
        // Search through entire file for markers
        var i = 0
        while i < data.count - 4 {
            if data[i] == 0xFF {
                let markerType = data[i+1]
                
                // Check for APP2 (0xE2) with MPF
                if markerType == 0xE2 && i + 8 < data.count {
                    let identifier = data.subdata(in: (i+4)..<(i+8))
                    if identifier == mpfIdentifier {
                        return (.mpf, i + 8)
                    }
                }
                // Check for APP3 (0xE3) with JPS
                else if markerType == 0xE3 && i + 14 < data.count {
                    // APP3 marker found, check for JPS identifier
                    let length = Int(readUInt16BE(from: data, at: i + 2))
                    if i + length + 2 <= data.count && length >= 10 {
                        let identifier = data.subdata(in: (i+4)..<(i+12))
                        if identifier == jpsIdentifier {
                            return (.jps, i)
                        }
                    }
                }
                
                // Skip to next potential marker
                if markerType >= 0xE0 && markerType <= 0xEF && i + 3 < data.count {
                    // APP markers have length, skip them
                    let length = Int(readUInt16BE(from: data, at: i + 2))
                    i += 2 + length
                } else if markerType == 0xDA {
                    // Start of Scan, image data follows, stop searching
                    break
                } else {
                    i += 2
                }
            } else {
                i += 1
            }
        }
        return nil
    }
    
    private static func findSTERChunk(in data: Data) -> UInt8? {
        // PNG chunks start after 8-byte signature
        var offset = 8
        
        while offset < data.count - 12 {
            // Read chunk length (4 bytes, big-endian)
            let length = Int(readUInt32BE(from: data, at: offset))
            
            // Read chunk type (4 bytes)
            let typeData = data.subdata(in: (offset + 4)..<(offset + 8))
            let type = String(data: typeData, encoding: .ascii) ?? ""
            
            if type == "sTER" && length == 1 {
                // sTER chunk found, read mode byte
                return data[offset + 8]
            }
            
            // Move to next chunk: 4 (length) + 4 (type) + length + 4 (CRC)
            offset += 12 + length
            
            // Stop at IDAT or IEND
            if type == "IDAT" || type == "IEND" {
                break
            }
        }
        return nil
    }
    
    private static func splitJPS(_ data: Data, markerOffset: Int, greyscale: Bool = true) throws -> SplitResult {
        // Read APP3 marker length
        let markerLength = Int(readUInt16BE(from: data, at: markerOffset + 2))
        guard markerOffset + markerLength <= data.count else {
            throw StereoError.invalidJPSStructure
        }
        
        // Skip identifier (8 bytes) and read descriptor length (2 bytes)
        let descriptorLengthOffset = markerOffset + 12
        let descriptorLength = Int(readUInt16BE(from: data, at: descriptorLengthOffset))
        
        guard descriptorLength >= 4 else {
            throw StereoError.invalidJPSStructure
        }
        
        // Read the 32-bit descriptor (MSB first)
        let descriptorOffset = descriptorLengthOffset + 2
        let descriptor = readUInt32BE(from: data, at: descriptorOffset)
        
        // Parse descriptor fields
        let mediaType = descriptor & 0xFF
        let layout = (descriptor >> 8) & 0xFF
        let flags = (descriptor >> 16) & 0xFF
        
        guard mediaType == 0x01 else { // SD_MTYPE_STEREOSCOPIC_IMAGE
            throw StereoError.unsupportedJPSType("monoscopic")
        }
        
        let isHalfHeight = (flags & 0x01) != 0
        let isHalfWidth = (flags & 0x02) != 0
        let isLeftFirst = (flags & 0x04) != 0

        // Determine stereo type based on layout
        let stereoType: StereoType
        let layoutName: String
        switch layout {
        case 0x02: // SD_LAYOUT_SIDEBYSIDE
            stereoType = isLeftFirst ? .lr : .rl
            layoutName = "sidebyside"
        case 0x03: // SD_LAYOUT_OVERUNDER
            stereoType = isLeftFirst ? .ab : .ba
            layoutName = "overunder"
        case 0x04: // SD_LAYOUT_ANAGLYPH
            return try splitAnaglyph(data, variant: .redCyan, greyscale: greyscale)
        case 0x01: // SD_LAYOUT_INTERLEAVED
            throw StereoError.unsupportedJPSType("interleaved")
        default:
            throw StereoError.unsupportedJPSType("unknown layout")
        }

        let logger = Logger(label: "stereo-splitter")
        logger.info("JPS layout detected", metadata: [
            "layout_code": "\(layout)",
            "layout_name": "\(layoutName)",
            "stereo_type": "\(stereoType.rawValue)",
            "left_first": "\(isLeftFirst)",
            "half_width": "\(isHalfWidth)",
            "half_height": "\(isHalfHeight)"
        ])

        // Half-resolution fields are upscaled back to full aspect after splitting
        let (left, right) = try splitSBS(data, type: stereoType, stretchX: isHalfWidth ? 2 : 1, stretchY: isHalfHeight ? 2 : 1)
        return SplitResult(leftURL: left, rightURL: right, baseline: nil, horizontalFOV: nil)
    }

    /// Splits an MPO (Multi-Picture Object) file into its stereo pair.
    /// Returns nil when the MPF data doesn't describe a stereo pair
    /// (e.g. it only holds thumbnail entries), so the caller can fall back to SBS.
    private static func splitMPO(_ mpoData: Data, headerOffset: Int) throws -> SplitResult? {
        // Read MP Endian (4 bytes)
        guard headerOffset + 4 <= mpoData.count else {
            throw StereoError.invalidMPOStructure
        }
        let endianData = mpoData.subdata(in: headerOffset..<(headerOffset + 4))
        let isLittleEndian = (endianData[0] == 0x49 && endianData[1] == 0x49)
        
        // Read Offset to First IFD (4 bytes)
        let offsetToFirstIFD = readUInt32(from: mpoData, at: headerOffset + 4, littleEndian: isLittleEndian)
        
        // Parse MP Index IFD
        let mpIndexIFDOffset = headerOffset + Int(offsetToFirstIFD)
        let entryCount = readUInt16(from: mpoData, at: mpIndexIFDOffset, littleEndian: isLittleEndian)
        
        var individualImages: [IndividualImage] = []
        
        // Parse MP Index IFD tags
        for i in 0..<Int(entryCount) {
            let tagOffset = mpIndexIFDOffset + 2 + (i * 12)
            let tagID = readUInt16(from: mpoData, at: tagOffset, littleEndian: isLittleEndian)
            
            if tagID == 0xB002 { // MPEntry
                let byteCount = readUInt32(from: mpoData, at: tagOffset + 4, littleEndian: isLittleEndian)
                let valueOffset = Int(readUInt32(from: mpoData, at: tagOffset + 8, littleEndian: isLittleEndian))
                let mpEntryDataOffset = headerOffset + valueOffset
                // Bound by the entry bytes present, not the declared count:
                // `byteCount/16` can reach ~268M and spin the serial queue for hours.
                let availableEntries = max(0, (mpoData.count - mpEntryDataOffset) / 16)
                let entryCount = min(Int(byteCount / 16), availableEntries)

                for j in 0..<entryCount {
                    let entryOffset = mpEntryDataOffset + (j * 16)

                    let imageAttribute = readUInt32(from: mpoData, at: entryOffset, littleEndian: isLittleEndian)
                    let imageSize = readUInt32(from: mpoData, at: entryOffset + 4, littleEndian: isLittleEndian)
                    let imageDataOffset = readUInt32(from: mpoData, at: entryOffset + 8, littleEndian: isLittleEndian)

                    // Extract MP Type Code (bits 0-23)
                    let mpTypeCode = imageAttribute & 0xFFFFFF

                    // Skip non-disparity images
                    guard mpTypeCode == 0x020002 else { continue }

                    let imageOffset = (imageDataOffset == 0) ? 0 : headerOffset + Int(imageDataOffset)

                    guard imageOffset + Int(imageSize) <= mpoData.count else {
                        throw StereoError.invalidImageData
                    }
                    let imageData = mpoData.subdata(in: imageOffset..<(imageOffset + Int(imageSize)))

                    let (mpIndividualNum, baseViewpointNum, baselineLength) = parseDisparityInfo(
                        from: imageData,
                        isLittleEndian: isLittleEndian
                    )

                    individualImages.append(IndividualImage(
                        imageData: imageData,
                        imageAttribute: imageAttribute,
                        imageSize: imageSize,
                        imageDataOffset: imageDataOffset,
                        mpIndividualNum: mpIndividualNum,
                        baseViewpointNum: baseViewpointNum,
                        baselineLength: baselineLength
                    ))
                }
            }
        }

        // Not a stereo MPO (e.g. an ordinary JPEG with MPF thumbnail entries):
        // let the caller fall back to other detection.
        guard individualImages.count >= 2 else {
            return nil
        }

        // Determine best stereo pair candidates
        let (leftIndex, rightIndex, baselineDistance) = selectStereoPair(images: individualImages)

        guard leftIndex < individualImages.count && rightIndex < individualImages.count else {
            throw StereoError.invalidImageIndices
        }

        // Save images to temporary files
        let leftURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("s2s_left_\(UUID().uuidString).jpg")
        let rightURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("s2s_right_\(UUID().uuidString).jpg")

        try individualImages[leftIndex].imageData.write(to: leftURL)
        try individualImages[rightIndex].imageData.write(to: rightURL)

        return SplitResult(leftURL: leftURL, rightURL: rightURL, baseline: baselineDistance, horizontalFOV: nil)
    }
    
    private static func parseDisparityInfo(from imageData: Data, isLittleEndian: Bool) -> (UInt32?, UInt32?, Double?) {
        let mpfIdentifier = Data([0x4D, 0x50, 0x46, 0x00])

        // Below the 8-byte window, `count - 8` underflows the `0..<` range.
        guard imageData.count > 8 else { return (nil, nil, nil) }

        for i in 0..<imageData.count - 8 {
            if imageData[i] == 0xFF && imageData[i+1] == 0xE2 {
                if i + 8 < imageData.count {
                    let identifier = imageData.subdata(in: (i+4)..<(i+8))
                    if identifier == mpfIdentifier {
                        let headerOffset = i + 8
                        let offsetToFirstIFD = readUInt32(from: imageData, at: headerOffset + 4, littleEndian: isLittleEndian)
                        var ifdOffset = headerOffset + Int(offsetToFirstIFD)

                        var mpIndividualNum: UInt32?
                        var baseViewpointNum: UInt32?
                        var baselineLength: Double?

                        // The first individual image's MPF holds the MP Index IFD first,
                        // with the MP Attribute IFD chained after it, so walk the IFD chain.
                        for _ in 0..<4 {
                            let entryCount = readUInt16(from: imageData, at: ifdOffset, littleEndian: isLittleEndian)

                            for j in 0..<Int(entryCount) {
                                let tagOffset = ifdOffset + 2 + (j * 12)
                                let tagID = readUInt16(from: imageData, at: tagOffset, littleEndian: isLittleEndian)

                                switch tagID {
                                case 0xB101: // MPIndividualNum
                                    mpIndividualNum = readUInt32(from: imageData, at: tagOffset + 8, littleEndian: isLittleEndian)
                                case 0xB204: // BaseViewpointNum
                                    baseViewpointNum = readUInt32(from: imageData, at: tagOffset + 8, littleEndian: isLittleEndian)
                                case 0xB206: // BaselineLength (RATIONAL)
                                    let valueOffset = Int(readUInt32(from: imageData, at: tagOffset + 8, littleEndian: isLittleEndian))
                                    baselineLength = readRational(from: imageData, at: headerOffset + valueOffset, littleEndian: isLittleEndian)
                                default:
                                    break
                                }
                            }

                            if mpIndividualNum != nil {
                                break
                            }
                            let nextIFDOffset = readUInt32(from: imageData, at: ifdOffset + 2 + Int(entryCount) * 12, littleEndian: isLittleEndian)
                            guard nextIFDOffset != 0 else { break }
                            ifdOffset = headerOffset + Int(nextIFDOffset)
                        }

                        if mpIndividualNum != nil || baseViewpointNum != nil || baselineLength != nil {
                            return (mpIndividualNum, baseViewpointNum, baselineLength)
                        }
                    }
                }
            }
        }

        return (nil, nil, nil)
    }

    private static func selectStereoPair(images: [IndividualImage]) -> (leftIndex: Int, rightIndex: Int, baseline: Double?) {
        // Treat a missing or zero BaselineLength as unknown so defaults can apply downstream
        func millimeters(_ baselineInMeters: Double?) -> Double? {
            guard let meters = baselineInMeters, meters > 0 else { return nil }
            return meters * 1000.0
        }

        guard images.count >= 2 else {
            return (0, 0, nil)
        }

        let baseViewpointNum = images.compactMap({ $0.baseViewpointNum }).first ?? 1
        let totalImages = images.count

        let isOddAndCentered = (totalImages % 2 == 1) && (baseViewpointNum == UInt32((totalImages + 1) / 2))

        if !isOddAndCentered {
            if let baseIndex = images.firstIndex(where: { $0.mpIndividualNum == baseViewpointNum }) {
                let oppositeNum = UInt32(totalImages) - baseViewpointNum + 1

                if let oppositeIndex = images.firstIndex(where: { $0.mpIndividualNum == oppositeNum }),
                   oppositeIndex != baseIndex {
                    // BaselineLength is measured from the base viewpoint, so the opposite
                    // image's value is the pair's baseline
                    let baseline = millimeters(images[oppositeIndex].baselineLength) ?? millimeters(images[baseIndex].baselineLength)

                    if baseIndex < oppositeIndex {
                        return (baseIndex, oppositeIndex, baseline)
                    } else {
                        return (oppositeIndex, baseIndex, baseline)
                    }
                }
            }
        }

        // Fallback: use the outermost images. When the base viewpoint sits in the
        // middle of an odd stack, both outer baselines are measured from the center,
        // so they add; otherwise both images record the same pair baseline.
        let firstBaseline = images[0].baselineLength
        let lastBaseline = images[images.count - 1].baselineLength
        let baseline: Double?
        if isOddAndCentered {
            baseline = millimeters((firstBaseline ?? 0.0) + (lastBaseline ?? 0.0))
        } else {
            baseline = millimeters(lastBaseline) ?? millimeters(firstBaseline)
        }
        return (0, images.count - 1, baseline)
    }
    
    // MARK: - Leia Image Format (RED Hydrogen One, Lume Pad)

    /// Splits a Leia Image Format (LIF / "H4V") photo: the primary JPEG is the
    /// left view, and the right view is stored as base64 JPEG data in the
    /// LImage:RightAlbedo XMP property (extended XMP). The views may be stored
    /// at different resolutions, so the larger one is downscaled to match.
    /// Returns nil when the JPEG carries no LImage right view.
    private static func splitLIF(_ data: Data, xmp: (standard: String, extended: String)) throws -> SplitResult? {
        guard let rightData = decodeXMPImage("LImage:RightAlbedo", from: xmp),
              isJPEG(rightData) || isPNG(rightData) else {
            return nil
        }

        guard let leftSource = CGImageSourceCreateWithData(data as CFData, nil),
              var leftImage = CGImageSourceCreateImageAtIndex(leftSource, CGImageSourceGetPrimaryImageIndex(leftSource), nil),
              let rightSource = CGImageSourceCreateWithData(rightData as CFData, nil),
              var rightImage = CGImageSourceCreateImageAtIndex(rightSource, 0, nil) else {
            throw StereoError.couldNotCreateImage
        }

        if leftImage.width != rightImage.width || leftImage.height != rightImage.height {
            if leftImage.width * leftImage.height > rightImage.width * rightImage.height {
                leftImage = try resized(leftImage, width: rightImage.width, height: rightImage.height)
            } else {
                rightImage = try resized(rightImage, width: leftImage.width, height: leftImage.height)
            }
        }

        let leftURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("s2s_left_\(UUID().uuidString).png")
        let rightURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("s2s_right_\(UUID().uuidString).png")
        try writePNG(leftImage, to: leftURL)
        try writePNG(rightImage, to: rightURL)

        return SplitResult(leftURL: leftURL, rightURL: rightURL, baseline: nil, horizontalFOV: nil)
    }

    /// Splits a Leia quad ("4V", _2x2 filename convention): four views in a
    /// 2x2 grid ordered leftmost to rightmost, so the top-left and bottom-right
    /// quadrants are the outermost stereo pair
    private static func splitQuad(_ data: Data) throws -> SplitResult {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw StereoError.couldNotCreateImageSource
        }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let image = CGImageSourceCreateImageAtIndex(source, index, nil) else {
            throw StereoError.couldNotCreateImage
        }
        guard image.width > 1 && image.height > 1 else {
            throw StereoError.imageTooSmall
        }

        let halfWidth = image.width / 2
        let halfHeight = image.height / 2
        let leftRect = CGRect(x: 0, y: 0, width: halfWidth, height: halfHeight)
        let rightRect = CGRect(x: (image.width + 1) / 2, y: (image.height + 1) / 2, width: halfWidth, height: halfHeight)

        let leftURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("s2s_left_\(UUID().uuidString)")
        let rightURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("s2s_right_\(UUID().uuidString)")
        try saveImage(source: source, index: index, cropRect: leftRect, to: leftURL)
        try saveImage(source: source, index: index, cropRect: rightRect, to: rightURL)

        return SplitResult(leftURL: leftURL, rightURL: rightURL, baseline: nil, horizontalFOV: nil)
    }

    // MARK: - RGB-D (color + depth) via DIBR

    /// Splits a side-by-side 2D+depth image (one half color, the other a
    /// grayscale depth map) and synthesizes the stereo pair via DIBR.
    /// The depth half is identified automatically as the half without chroma;
    /// the depth polarity (white = near vs. white = far) is taken from
    /// depthPolarity, or inferred from the image composition when .auto.
    private static func splitRGBD(_ data: Data, depthPolarity: DepthPolarity = .auto) throws -> SplitResult {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) else {
            throw StereoError.couldNotCreateImage
        }
        guard image.width > 1 && image.height > 1 else {
            throw StereoError.imageTooSmall
        }

        let halfWidth = image.width / 2
        guard let first = image.cropping(to: CGRect(x: 0, y: 0, width: halfWidth, height: image.height)),
              let second = image.cropping(to: CGRect(x: (image.width + 1) / 2, y: 0, width: halfWidth, height: image.height)) else {
            throw StereoError.couldNotCropImage
        }

        let firstChroma = try averageChroma(of: first)
        let secondChroma = try averageChroma(of: second)
        let (colorImage, depthImage) = firstChroma >= secondChroma ? (first, second) : (second, first)

        let nearness = try nearnessMap(from: depthImage, width: colorImage.width, height: colorImage.height, whiteIsNear: depthPolarity.whiteIsNear)
        return try synthesizeStereoPair(color: colorImage, nearness: nearness)
    }

    /// Synthesizes a stereo pair from separate color and depth images
    /// (a left/right upload with type=rgbd: first image color, second depth)
    static func splitRGBDPair(colorData: Data, depthData: Data, depthPolarity: DepthPolarity = .auto) throws -> SplitResult {
        guard let colorSource = CGImageSourceCreateWithData(colorData as CFData, nil),
              let colorImage = CGImageSourceCreateImageAtIndex(colorSource, CGImageSourceGetPrimaryImageIndex(colorSource), nil),
              let depthSource = CGImageSourceCreateWithData(depthData as CFData, nil),
              let depthImage = CGImageSourceCreateImageAtIndex(depthSource, CGImageSourceGetPrimaryImageIndex(depthSource), nil) else {
            throw StereoError.couldNotCreateImage
        }
        let nearness = try nearnessMap(from: depthImage, width: colorImage.width, height: colorImage.height, whiteIsNear: depthPolarity.whiteIsNear)
        return try synthesizeStereoPair(color: colorImage, nearness: nearness)
    }

    /// Splits a Google depth photo (GDepth XMP, e.g. Lens Blur): the depth map
    /// lives in GDepth:Data and the unblurred original in GImage:Data.
    /// Returns nil when the XMP carries no depth payload.
    private static func splitGDepth(_ data: Data, xmp: (standard: String, extended: String), depthPolarity: DepthPolarity = .auto) throws -> SplitResult? {
        guard let depthData = decodeXMPImage("GDepth:Data", from: xmp),
              let depthSource = CGImageSourceCreateWithData(depthData as CFData, nil),
              let depthImage = CGImageSourceCreateImageAtIndex(depthSource, 0, nil) else {
            return nil
        }

        // Prefer the embedded unblurred original over the (possibly lens-blurred) primary
        let colorData = decodeXMPImage("GImage:Data", from: xmp) ?? data
        guard let colorSource = CGImageSourceCreateWithData(colorData as CFData, nil),
              let colorImage = CGImageSourceCreateImageAtIndex(colorSource, CGImageSourceGetPrimaryImageIndex(colorSource), nil) else {
            throw StereoError.couldNotCreateImage
        }

        // An explicit polarity wins; otherwise use the format's declaration
        // (RangeInverse encodes inverse depth, white = near; RangeLinear is the opposite)
        let format = xmpProperty("GDepth:Format", in: xmp.standard) ?? xmpProperty("GDepth:Format", in: xmp.extended) ?? "RangeInverse"
        let whiteIsNear = depthPolarity.whiteIsNear ?? (format.lowercased() != "rangelinear")

        let nearness = try nearnessMap(from: depthImage, width: colorImage.width, height: colorImage.height, whiteIsNear: whiteIsNear)
        return try synthesizeStereoPair(color: colorImage, nearness: nearness)
    }

    /// Average chroma of an image, used to tell the color half from the
    /// grayscale depth half of a 2D+Z composite
    private static func averageChroma(of image: CGImage) throws -> Double {
        let pixels = try rgbaPixels(of: image)
        var total = 0
        var samples = 0
        let pixelCount = image.width * image.height
        let stride = max(1, pixelCount / 10000)
        var i = 0
        while i < pixelCount {
            let red = Int(pixels[i * 4])
            let green = Int(pixels[i * 4 + 1])
            let blue = Int(pixels[i * 4 + 2])
            total += abs(red - green) + abs(green - blue)
            samples += 1
            i += stride
        }
        return samples > 0 ? Double(total) / Double(samples) : 0
    }

    /// Renders a depth map into a per-pixel nearness buffer (1 = nearest)
    /// at the color image's dimensions. Pass nil for whiteIsNear to infer the
    /// depth polarity from the image composition.
    private static func nearnessMap(from depthImage: CGImage, width: Int, height: Int, whiteIsNear: Bool?) throws -> [Float] {
        try ImageLimits.ensureWithinLimit(width: width, height: height)
        var gray = [UInt8](repeating: 0, count: width * height)
        guard let context = CGContext(
            data: &gray,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            throw StereoError.couldNotCreateContext
        }
        context.interpolationQuality = .high
        context.draw(depthImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        let whiteNear = whiteIsNear ?? depthPolarityIsWhiteNear(gray, width: width, height: height)
        return gray.map { whiteNear ? Float($0) / 255.0 : 1.0 - Float($0) / 255.0 }
    }

    /// Depth polarity heuristic: the center of a photo is usually the near
    /// subject and the borders far background, so when the center of the depth
    /// map is brighter than its borders, white means near.
    private static func depthPolarityIsWhiteNear(_ gray: [UInt8], width: Int, height: Int) -> Bool {
        var centerTotal = 0, centerCount = 0, borderTotal = 0, borderCount = 0
        var y = 0
        while y < height {
            var x = 0
            while x < width {
                let inCenter = x >= width / 4 && x < width * 3 / 4 && y >= height / 4 && y < height * 3 / 4
                if inCenter {
                    centerTotal += Int(gray[y * width + x])
                    centerCount += 1
                } else {
                    borderTotal += Int(gray[y * width + x])
                    borderCount += 1
                }
                x += 4
            }
            y += 4
        }
        guard centerCount > 0, borderCount > 0 else { return true }
        return centerTotal * borderCount > borderTotal * centerCount
    }

    /// Basic depth-image-based rendering: forward-warps the color image into a
    /// left and right view by shifting pixels horizontally in proportion to
    /// nearness, using a z-buffer for occlusions and filling disocclusion holes
    /// from the background. The median nearness is placed at the screen plane.
    private static func synthesizeStereoPair(color: CGImage, nearness: [Float]) throws -> SplitResult {
        let width = color.width
        let height = color.height
        guard nearness.count == width * height else {
            throw StereoError.couldNotCreateImage
        }
        let pixels = try rgbaPixels(of: color)

        // Median nearness becomes the zero-disparity convergence plane
        var histogram = [Int](repeating: 0, count: 256)
        for value in nearness {
            histogram[Int(max(0, min(255, value * 255)))] += 1
        }
        var cumulative = 0
        var median: Float = 0.5
        for (bin, binCount) in histogram.enumerated() {
            cumulative += binCount
            if cumulative >= nearness.count / 2 {
                median = Float(bin) / 255.0
                break
            }
        }

        // Total disparity budget: 3% of image width, split between the eyes
        let maxShift = Float(width) * 0.03

        func renderEye(sign: Float) throws -> CGImage {
            var output = [UInt8](repeating: 0, count: width * height * 4)
            var zBuffer = [Float](repeating: -.infinity, count: width * height)

            for y in 0..<height {
                let row = y * width
                for x in 0..<width {
                    let i = row + x
                    let shift = (nearness[i] - median) * maxShift * 0.5 * sign
                    let targetX = x + Int(shift.rounded())
                    guard targetX >= 0 && targetX < width else { continue }
                    let target = row + targetX
                    if nearness[i] > zBuffer[target] {
                        zBuffer[target] = nearness[i]
                        output[target * 4] = pixels[i * 4]
                        output[target * 4 + 1] = pixels[i * 4 + 1]
                        output[target * 4 + 2] = pixels[i * 4 + 2]
                        output[target * 4 + 3] = 255
                    }
                }
            }

            // Fill disocclusion holes from the background side: of the two nearest
            // written neighbors in the row, copy the one that is farther away
            for y in 0..<height {
                let row = y * width
                var x = 0
                while x < width {
                    if zBuffer[row + x] != -.infinity {
                        x += 1
                        continue
                    }
                    var holeEnd = x
                    while holeEnd < width && zBuffer[row + holeEnd] == -.infinity {
                        holeEnd += 1
                    }
                    let leftNeighbor = x > 0 ? row + x - 1 : -1
                    let rightNeighbor = holeEnd < width ? row + holeEnd : -1
                    let source: Int
                    if leftNeighbor >= 0 && rightNeighbor >= 0 {
                        source = zBuffer[leftNeighbor] <= zBuffer[rightNeighbor] ? leftNeighbor : rightNeighbor
                    } else if leftNeighbor >= 0 {
                        source = leftNeighbor
                    } else if rightNeighbor >= 0 {
                        source = rightNeighbor
                    } else {
                        break
                    }
                    for hole in x..<holeEnd {
                        output[(row + hole) * 4] = output[source * 4]
                        output[(row + hole) * 4 + 1] = output[source * 4 + 1]
                        output[(row + hole) * 4 + 2] = output[source * 4 + 2]
                        output[(row + hole) * 4 + 3] = 255
                    }
                    x = holeEnd
                }
            }

            return try imageFromRGBA(output, width: width, height: height)
        }

        // Near content shifts right in the left eye's view and left in the right eye's
        let leftImage = try renderEye(sign: 1)
        let rightImage = try renderEye(sign: -1)

        let leftURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("s2s_left_\(UUID().uuidString).png")
        let rightURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("s2s_right_\(UUID().uuidString).png")
        try writePNG(leftImage, to: leftURL)
        try writePNG(rightImage, to: rightURL)

        return SplitResult(leftURL: leftURL, rightURL: rightURL, baseline: nil, horizontalFOV: nil)
    }

    // MARK: - Autostereogram (single-image stereogram / Magic Eye)

    /// Recovers the hidden depth from a single-image stereogram and synthesizes
    /// a stereo pair via DIBR, so the shape can be seen without free-viewing.
    ///
    /// A stereogram is built by horizontally repeating a pattern whose local
    /// period is modulated by depth. Decoding inverts that: for each pixel we
    /// find the nearby horizontal separation that best matches (the pattern's
    /// local repeat distance), which reveals the depth. Random-dot stereograms
    /// decode cleanly; textured "wallpaper" ones are noisier best-effort.
    private static func splitAutostereogram(_ data: Data, eyeSeparation: Int?, vergence: Vergence) throws -> SplitResult {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) else {
            throw StereoError.couldNotCreateImage
        }
        let width = image.width
        let height = image.height
        guard width > 16 && height > 4 else {
            throw StereoError.imageTooSmall
        }

        // Depth is low-frequency, so recover it at a capped analysis resolution
        // (bounding cost on large inputs) and upscale the nearness map for DIBR,
        // which still runs at full resolution.
        let analysisMax = 800
        let scale = min(1.0, Double(analysisMax) / Double(max(width, height)))
        let aWidth = max(16, Int((Double(width) * scale).rounded()))
        let aHeight = max(4, Int((Double(height) * scale).rounded()))
        let grey = try greyscalePixels(of: image, width: aWidth, height: aHeight)

        // The base pattern period is the separation of the (dominant) background.
        // Clamp before the Int conversion, else a huge period rounds to 2^63 and
        // traps. The guard below rejects anything >= aWidth, so the cap is lossless.
        let scaledSeparation = eyeSeparation.map { max(8, Int(min(Double($0) * scale, Double(aWidth)).rounded())) }
        let period = scaledSeparation ?? estimatePeriod(grey, width: aWidth, height: aHeight)
        guard period >= 8 && period < aWidth else {
            throw StereoError.couldNotRecoverDepth
        }

        let smallNearness = recoverStereogramDepth(grey, width: aWidth, height: aHeight, period: period, vergence: vergence)
        let nearness = resampleNearness(smallNearness, fromWidth: aWidth, fromHeight: aHeight, toWidth: width, toHeight: height)
        return try synthesizeStereoPair(color: image, nearness: nearness)
    }

    /// Bilinearly resamples a nearness buffer to new dimensions
    private static func resampleNearness(_ src: [Float], fromWidth: Int, fromHeight: Int, toWidth: Int, toHeight: Int) -> [Float] {
        if fromWidth == toWidth && fromHeight == toHeight { return src }
        var dst = [Float](repeating: 0, count: toWidth * toHeight)
        let xRatio = Double(fromWidth - 1) / Double(max(1, toWidth - 1))
        let yRatio = Double(fromHeight - 1) / Double(max(1, toHeight - 1))
        for y in 0..<toHeight {
            let sy = Double(y) * yRatio
            let y0 = Int(sy)
            let y1 = min(fromHeight - 1, y0 + 1)
            let fy = Float(sy - Double(y0))
            for x in 0..<toWidth {
                let sx = Double(x) * xRatio
                let x0 = Int(sx)
                let x1 = min(fromWidth - 1, x0 + 1)
                let fx = Float(sx - Double(x0))
                let top = src[y0 * fromWidth + x0] * (1 - fx) + src[y0 * fromWidth + x1] * fx
                let bottom = src[y1 * fromWidth + x0] * (1 - fx) + src[y1 * fromWidth + x1] * fx
                dst[y * toWidth + x] = top * (1 - fy) + bottom * fy
            }
        }
        return dst
    }

    /// Estimates the base pattern period by finding the horizontal shift that
    /// minimizes whole-image self-difference (the most common repeat distance,
    /// i.e. the background separation).
    private static func estimatePeriod(_ grey: [Float], width: Int, height: Int) -> Int {
        let minPeriod = max(16, width / 40)
        let maxPeriod = width / 3
        guard maxPeriod > minPeriod else { return minPeriod }

        var bestShift = minPeriod
        var bestScore = Float.greatestFiniteMagnitude
        let rowStep = max(1, height / 100) // subsample rows for speed
        for shift in minPeriod...maxPeriod {
            var total: Float = 0
            var count = 0
            var y = 0
            while y < height {
                let row = y * width
                var x = shift
                while x < width {
                    total += abs(grey[row + x] - grey[row + x - shift])
                    count += 1
                    x += 1
                }
                y += rowStep
            }
            let score = count > 0 ? total / Float(count) : .greatestFiniteMagnitude
            if score < bestScore {
                bestScore = score
                bestShift = shift
            }
        }
        return bestShift
    }

    /// Per-pixel depth recovery. For each pixel, searches horizontal separations
    /// on one side of the background period for the best local (windowed) match,
    /// bidirectionally so both image edges are covered. Wall-eyed stereograms
    /// place nearer surfaces at smaller separations than the background; cross-
    /// eyed ones at larger. The result is a normalized nearness map (1 = nearest).
    private static func recoverStereogramDepth(_ grey: [Float], width: Int, height: Int, period: Int, vergence: Vergence) -> [Float] {
        let hWin = 3 // horizontal match half-window
        let vWin = 1 // vertical match half-window
        let band = max(6, period * 3 / 10) // depth-induced separation range

        // Wall-eyed: nearer = smaller separation, so search [period - band, period].
        // Cross-eyed: nearer = larger separation, so search [period, period + band].
        let sMin: Int
        let sMax: Int
        switch vergence {
        case .divergent:
            sMin = max(8, period - band)
            sMax = period
        case .cross:
            sMin = period
            sMax = min(width - 1, period + band)
        }

        var bestSad = [Float](repeating: .greatestFiniteMagnitude, count: width * height)
        var bestSep = [Float](repeating: Float(period), count: width * height)
        // Reused scratch buffers
        var diff = [Float](repeating: 0, count: width * height)
        var rowBlur = [Float](repeating: 0, count: width * height)
        var sad = [Float](repeating: 0, count: width * height)

        for s in sMin...sMax {
            // Per-pixel difference to the better-matching neighbor s pixels to the
            // left or right (bidirectional covers both edges).
            for y in 0..<height {
                let row = y * width
                for x in 0..<width {
                    var best = Float.greatestFiniteMagnitude
                    if x - s >= 0 {
                        best = abs(grey[row + x] - grey[row + x - s])
                    }
                    if x + s < width {
                        let d = abs(grey[row + x] - grey[row + x + s])
                        if d < best { best = d }
                    }
                    diff[row + x] = best
                }
            }
            boxBlurHorizontal(diff, into: &rowBlur, width: width, height: height, radius: hWin)
            boxBlurVertical(rowBlur, into: &sad, width: width, height: height, radius: vWin)

            for i in 0..<(width * height) where sad[i] < bestSad[i] {
                bestSad[i] = sad[i]
                bestSep[i] = Float(s)
            }
        }

        // Disparity from the background period, clamped to the near side.
        var nearness = [Float](repeating: 0, count: width * height)
        for i in 0..<(width * height) {
            let disparity = vergence == .divergent ? Float(period) - bestSep[i] : bestSep[i] - Float(period)
            nearness[i] = max(0, disparity)
        }

        medianFilter5(&nearness, width: width, height: height)

        // Normalize to [0, 1] by the near extreme.
        var maxNear: Float = 0
        for v in nearness where v > maxNear { maxNear = v }
        if maxNear > 0 {
            for i in 0..<nearness.count { nearness[i] /= maxNear }
        }
        return nearness
    }

    /// Horizontal box blur (mean over ±radius) via a running sum
    private static func boxBlurHorizontal(_ src: [Float], into dst: inout [Float], width: Int, height: Int, radius: Int) {
        let window = Float(2 * radius + 1)
        for y in 0..<height {
            let row = y * width
            var sum: Float = 0
            for k in -radius...radius {
                sum += src[row + min(width - 1, max(0, k))]
            }
            for x in 0..<width {
                dst[row + x] = sum / window
                let outIndex = x - radius
                let inIndex = x + radius + 1
                sum -= src[row + min(width - 1, max(0, outIndex))]
                sum += src[row + min(width - 1, max(0, inIndex))]
            }
        }
    }

    /// Vertical box blur (mean over ±radius) via a running sum
    private static func boxBlurVertical(_ src: [Float], into dst: inout [Float], width: Int, height: Int, radius: Int) {
        let window = Float(2 * radius + 1)
        for x in 0..<width {
            var sum: Float = 0
            for k in -radius...radius {
                sum += src[min(height - 1, max(0, k)) * width + x]
            }
            for y in 0..<height {
                dst[y * width + x] = sum / window
                let outIndex = y - radius
                let inIndex = y + radius + 1
                sum -= src[min(height - 1, max(0, outIndex)) * width + x]
                sum += src[min(height - 1, max(0, inIndex)) * width + x]
            }
        }
    }

    /// In-place 5x5 median filter to remove speckle from the recovered depth
    private static func medianFilter5(_ buffer: inout [Float], width: Int, height: Int) {
        let source = buffer
        var window = [Float](repeating: 0, count: 25)
        for y in 0..<height {
            for x in 0..<width {
                var n = 0
                for dy in -2...2 {
                    let yy = min(height - 1, max(0, y + dy))
                    for dx in -2...2 {
                        let xx = min(width - 1, max(0, x + dx))
                        window[n] = source[yy * width + xx]
                        n += 1
                    }
                }
                window.sort()
                buffer[y * width + x] = window[12]
            }
        }
    }

    /// Renders an image to a single-channel greyscale Float buffer in [0, 255],
    /// optionally resampled to the given dimensions
    private static func greyscalePixels(of image: CGImage, width: Int? = nil, height: Int? = nil) throws -> [Float] {
        let width = width ?? image.width
        let height = height ?? image.height
        try ImageLimits.ensureWithinLimit(width: width, height: height)
        var grey = [UInt8](repeating: 0, count: width * height)
        guard let context = CGContext(
            data: &grey,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else {
            throw StereoError.couldNotCreateContext
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return grey.map { Float($0) }
    }

    // MARK: - VR photo (Google .vr.jpg: Cardboard Camera, VR180 cameras)

    private static let xmpSignature = Data("http://ns.adobe.com/xap/1.0/\0".utf8)
    private static let extendedXMPSignature = Data("http://ns.adobe.com/xmp/extension/\0".utf8)

    /// Splits a Google VR photo (.vr.jpg, written by Cardboard Camera and VR180
    /// cameras such as the Lenovo Mirage): the primary JPEG is the left-eye image,
    /// and the right-eye image is stored as base64 JPEG data in the GImage:Data
    /// XMP property (usually in extended XMP).
    /// https://developers.google.com/vr/reference/cardboard-camera-vr-photo-format
    /// Returns nil when the JPEG carries no embedded right-eye image.
    private static func splitVRPhoto(_ data: Data, xmp: (standard: String, extended: String)) throws -> SplitResult? {
        // Google's depth-map metadata (GDepth) also stores a GImage:Data payload,
        // but there it holds the unblurred original, not a right-eye view
        guard !xmp.standard.contains("GDepth:") && !xmp.extended.contains("GDepth:") else {
            return nil
        }

        guard let rightData = decodeXMPImage("GImage:Data", from: xmp),
              isJPEG(rightData) || isPNG(rightData) else {
            return nil
        }

        let leftURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("s2s_left_\(UUID().uuidString).jpg")
        let rightURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("s2s_right_\(UUID().uuidString).jpg")

        // The original file's primary image is the left eye
        try data.write(to: leftURL)
        try rightData.write(to: rightURL)

        return SplitResult(
            leftURL: leftURL,
            rightURL: rightURL,
            baseline: nil,
            horizontalFOV: panoramaHorizontalFOV(fromXMP: xmp.standard)
        )
    }

    /// VR photos are equirectangular panoramas: GPano metadata gives
    /// the horizontal angle the image spans. The angle only fits the spatial photo's
    /// pinhole camera model when the panorama spans less than 180°.
    private static func panoramaHorizontalFOV(fromXMP xmp: String) -> Double? {
        guard let cropped = xmpProperty("GPano:CroppedAreaImageWidthPixels", in: xmp).flatMap(Double.init),
              let full = xmpProperty("GPano:FullPanoWidthPixels", in: xmp).flatMap(Double.init),
              full > 0 else {
            return nil
        }
        let fov = cropped / full * 360.0
        guard fov > 0 && fov < 180 else { return nil }
        return fov
    }

    /// Collects the standard XMP packet, and reassembles extended XMP from its
    /// APP1 chunks (each chunk: signature + 32-byte GUID + 4-byte total length +
    /// 4-byte chunk offset + payload).
    private static func extractXMP(from data: Data) -> (standard: String, extended: String)? {
        var standard = Data()
        var extendedChunks: [Data: [(offset: Int, payload: Data)]] = [:]
        var extendedLengths: [Data: Int] = [:]

        var i = 2
        while i + 4 <= data.count && data[i] == 0xFF {
            let marker = data[i + 1]
            if marker == 0xFF { // fill byte
                i += 1
                continue
            }
            if marker == 0xDA || marker == 0xD9 { // start of scan / end of image
                break
            }
            if marker == 0x01 || (0xD0...0xD7).contains(marker) { // standalone markers
                i += 2
                continue
            }
            let length = Int(readUInt16BE(from: data, at: i + 2))
            guard length >= 2, i + 2 + length <= data.count else { break }
            if marker == 0xE1 {
                let body = data.subdata(in: (i + 4)..<(i + 2 + length))
                if body.starts(with: xmpSignature) {
                    standard.append(body.dropFirst(xmpSignature.count))
                } else if body.starts(with: extendedXMPSignature),
                          body.count >= extendedXMPSignature.count + 40 {
                    let headerStart = extendedXMPSignature.count
                    let guid = body.subdata(in: headerStart..<(headerStart + 32))
                    let fullLength = Int(readUInt32BE(from: body, at: headerStart + 32))
                    let chunkOffset = Int(readUInt32BE(from: body, at: headerStart + 36))
                    let payload = body.subdata(in: (headerStart + 40)..<body.count)
                    extendedChunks[guid, default: []].append((chunkOffset, payload))
                    extendedLengths[guid] = fullLength
                }
            }
            i += 2 + length
        }

        guard !standard.isEmpty,
              let standardString = String(data: standard, encoding: .utf8) else {
            return nil
        }

        // Prefer the extended XMP that the standard packet points at
        let referencedGUID = xmpProperty("xmpNote:HasExtendedXMP", in: standardString).flatMap { Data($0.utf8) }
        let guid = referencedGUID.flatMap { extendedChunks[$0] != nil ? $0 : nil } ?? extendedChunks.keys.first

        var extendedString = ""
        if let guid, let chunks = extendedChunks[guid], let declaredLength = extendedLengths[guid],
           declaredLength > 0, declaredLength <= 512 * 1024 * 1024 {
            // Size to the chunk data delivered, not the declared length: a ~70KB
            // upload could otherwise declare 512MB and force that allocation.
            let dataEnd = chunks.reduce(0) { $1.0 >= 0 ? max($0, $1.0 + $1.1.count) : $0 }
            let assembledLength = min(declaredLength, dataEnd)
            var assembled = Data(count: assembledLength)
            for (offset, payload) in chunks {
                guard offset >= 0, offset + payload.count <= assembledLength else { continue }
                assembled.replaceSubrange(offset..<(offset + payload.count), with: payload)
            }
            extendedString = String(data: assembled, encoding: .utf8)
                ?? String(data: assembled, encoding: .isoLatin1)
                ?? ""
        }

        return (standard: standardString, extended: extendedString)
    }

    /// Decodes a base64 payload property (e.g. GImage:Data, GDepth:Data) from
    /// extended or standard XMP. Google writers emit unpadded base64, which
    /// Foundation rejects, so padding is restored first.
    private static func decodeXMPImage(_ name: String, from xmp: (standard: String, extended: String)) -> Data? {
        guard let encoded = xmpProperty(name, in: xmp.extended) ?? xmpProperty(name, in: xmp.standard) else {
            return nil
        }
        var base64 = encoded.filter { !$0.isWhitespace }
        if base64.count % 4 != 0 {
            base64 += String(repeating: "=", count: 4 - base64.count % 4)
        }
        return Data(base64Encoded: base64, options: .ignoreUnknownCharacters)
    }

    /// Reads an XMP property serialized either as an XML attribute (name="value")
    /// or as an element (<name>value</name>)
    private static func xmpProperty(_ name: String, in xmp: String) -> String? {
        if let attrStart = xmp.range(of: name + "=\""),
           let attrEnd = xmp.range(of: "\"", range: attrStart.upperBound..<xmp.endIndex) {
            return String(xmp[attrStart.upperBound..<attrEnd.lowerBound])
        }
        if let elementStart = xmp.range(of: "<" + name + ">"),
           let elementEnd = xmp.range(of: "</" + name + ">", range: elementStart.upperBound..<xmp.endIndex) {
            return String(xmp[elementStart.upperBound..<elementEnd.lowerBound])
        }
        return nil
    }

    private static func splitSBS(_ data: Data, type: StereoType, stretchX: Int = 1, stretchY: Int = 1) throws -> (leftURL: URL, rightURL: URL) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw StereoError.couldNotCreateImageSource
        }

        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let image = CGImageSourceCreateImageAtIndex(source, index, nil) else {
            throw StereoError.couldNotCreateImage
        }

        guard image.width > 1 && image.height > 1 else {
            throw StereoError.imageTooSmall
        }

        let leftRect: CGRect
        let rightRect: CGRect

        switch type {
        case .lr:
            // Standard side-by-side: left on left, right on right
            leftRect = CGRect(x: 0, y: 0,
                            width: image.width / 2, height: image.height)
            rightRect = CGRect(x: (image.width + 1) / 2, y: 0,
                             width: image.width / 2, height: image.height)
        case .rl:
            // Reversed side-by-side: right on left, left on right
            rightRect = CGRect(x: 0, y: 0,
                             width: image.width / 2, height: image.height)
            leftRect = CGRect(x: (image.width + 1) / 2, y: 0,
                            width: image.width / 2, height: image.height)
        case .ba:
            // Below-above: right on top, left on bottom
            rightRect = CGRect(x: 0, y: 0,
                             width: image.width, height: image.height / 2)
            leftRect = CGRect(x: 0, y: (image.height + 1) / 2,
                            width: image.width, height: image.height / 2)
        case .ab:
            // Above-below: left on top, right on bottom
            leftRect = CGRect(x: 0, y: 0,
                            width: image.width, height: image.height / 2)
            rightRect = CGRect(x: 0, y: (image.height + 1) / 2,
                             width: image.width, height: image.height / 2)
        default:
            // Anaglyph/RGB-D are handled by dedicated splitters before reaching here
            throw StereoError.unsupportedFormat
        }

        let leftURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("s2s_left_\(UUID().uuidString)")
        let rightURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("s2s_right_\(UUID().uuidString)")

        try saveImage(source: source, index: index, cropRect: leftRect, stretchX: stretchX, stretchY: stretchY, to: leftURL)
        try saveImage(source: source, index: index, cropRect: rightRect, stretchX: stretchX, stretchY: stretchY, to: rightURL)

        return (leftURL, rightURL)
    }

    private static func saveImage(source: CGImageSource, index: Int, cropRect: CGRect, stretchX: Int = 1, stretchY: Int = 1, to url: URL) throws {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else {
            throw StereoError.couldNotGetImageProperties
        }

        guard let typeIdentifier = CGImageSourceGetType(source) else {
            throw StereoError.couldNotGetImageType
        }

        guard let originalImage = CGImageSourceCreateImageAtIndex(source, index, nil),
              let croppedImage = originalImage.cropping(to: cropRect) else {
            throw StereoError.couldNotCropImage
        }

        var outputImage = croppedImage
        if stretchX != 1 || stretchY != 1 {
            outputImage = try stretched(croppedImage, byX: stretchX, y: stretchY)
        }

        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, typeIdentifier, 1, nil) else {
            throw StereoError.couldNotCreateDestination
        }

        CGImageDestinationAddImage(destination, outputImage, properties as CFDictionary)

        guard CGImageDestinationFinalize(destination) else {
            throw StereoError.couldNotSaveImage
        }
    }

    /// Upscales an image by integer factors (used to restore full aspect for
    /// half-resolution stereo fields)
    private static func stretched(_ image: CGImage, byX stretchX: Int, y stretchY: Int) throws -> CGImage {
        return try resized(image, width: image.width * stretchX, height: image.height * stretchY)
    }

    /// Resamples an image to the given dimensions
    private static func resized(_ image: CGImage, width: Int, height: Int) throws -> CGImage {
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw StereoError.couldNotCreateContext
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let result = context.makeImage() else {
            throw StereoError.couldNotCreateImage
        }
        return result
    }

    /// Writes a CGImage to disk as PNG
    private static func writePNG(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw StereoError.couldNotCreateDestination
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw StereoError.couldNotSaveImage
        }
    }

    /// Renders an image into an RGBA8 buffer
    private static func rgbaPixels(of image: CGImage) throws -> [UInt8] {
        try ImageLimits.ensureWithinLimit(width: image.width, height: image.height)
        var pixels = [UInt8](repeating: 0, count: image.width * image.height * 4)
        guard let context = CGContext(
            data: &pixels,
            width: image.width,
            height: image.height,
            bitsPerComponent: 8,
            bytesPerRow: image.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw StereoError.couldNotCreateContext
        }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return pixels
    }

    /// Builds a CGImage from an RGBA8 buffer
    private static func imageFromRGBA(_ pixels: [UInt8], width: Int, height: Int) throws -> CGImage {
        var pixels = pixels
        guard let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let image = context.makeImage() else {
            throw StereoError.couldNotCreateContext
        }
        return image
    }

    // MARK: - Multi-image containers (spatial/stereo HEIC, multi-page TIFF, ...)

    /// Extracts a stereo pair from a container holding two or more images,
    /// such as an existing Apple spatial HEIC or a stereo HEIF. Uses the
    /// stereo-pair group metadata to identify the eyes when present, and
    /// recovers baseline/FOV from the camera metadata so existing spatial
    /// photos can be re-parameterized. Returns nil for single-image containers.
    private static func splitMultiImageContainer(_ data: Data) throws -> SplitResult? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw StereoError.unsupportedFormat
        }
        let count = CGImageSourceGetCount(source)
        guard count >= 2 else {
            return nil
        }

        var leftIndex = 0
        var rightIndex = 1
        if let properties = CGImageSourceCopyProperties(source, nil) as? [CFString: Any],
           let groups = properties[kCGImagePropertyGroups] as? [[CFString: Any]] {
            for group in groups {
                guard let groupType = group[kCGImagePropertyGroupType] as? String,
                      groupType == (kCGImagePropertyGroupTypeStereoPair as String),
                      let left = group[kCGImagePropertyGroupImageIndexLeft] as? Int,
                      let right = group[kCGImagePropertyGroupImageIndexRight] as? Int,
                      left < count, right < count else {
                    continue
                }
                leftIndex = left
                rightIndex = right
                break
            }
        }

        // Recover spatial metadata so it survives re-conversion unless overridden
        let leftCamera = cameraMetadata(of: source, at: leftIndex)
        let rightCamera = cameraMetadata(of: source, at: rightIndex)
        var baseline: Double?
        if let leftPosition = leftCamera.position, let rightPosition = rightCamera.position,
           leftPosition.count == 3, rightPosition.count == 3 {
            let dx = rightPosition[0] - leftPosition[0]
            let dy = rightPosition[1] - leftPosition[1]
            let dz = rightPosition[2] - leftPosition[2]
            let meters = (dx * dx + dy * dy + dz * dz).squareRoot()
            baseline = meters > 0 ? meters * 1000.0 : nil
        }
        var fov: Double?
        if let focalLengthX = leftCamera.focalLengthX, let width = leftCamera.width, focalLengthX > 0 {
            fov = 2 * atan(width / (2 * focalLengthX)) * 180 / .pi
        }

        let leftURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("s2s_left_\(UUID().uuidString).heic")
        let rightURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("s2s_right_\(UUID().uuidString).heic")
        try extractImage(from: source, at: leftIndex, to: leftURL)
        try extractImage(from: source, at: rightIndex, to: rightURL)

        return SplitResult(leftURL: leftURL, rightURL: rightURL, baseline: baseline, horizontalFOV: fov)
    }

    private static func cameraMetadata(of source: CGImageSource, at index: Int) -> (position: [Double]?, focalLengthX: Double?, width: Double?) {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] else {
            return (nil, nil, nil)
        }
        let width = properties[kCGImagePropertyPixelWidth] as? Double
        guard let heif = properties[kCGImagePropertyHEIFDictionary] as? [CFString: Any] else {
            return (nil, nil, width)
        }
        let extrinsics = heif[kIIOMetadata_CameraExtrinsicsKey] as? [CFString: Any]
        let position = extrinsics?[kIIOCameraExtrinsics_Position] as? [Double]
        let model = heif[kIIOMetadata_CameraModelKey] as? [CFString: Any]
        let intrinsics = model?[kIIOCameraModel_Intrinsics] as? [Double]
        return (position, intrinsics?.first, width)
    }

    private static func extractImage(from source: CGImageSource, at index: Int, to url: URL) throws {
        guard let typeIdentifier = CGImageSourceGetType(source),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, typeIdentifier, 1, nil) else {
            throw StereoError.couldNotCreateDestination
        }
        let options: [CFString: Any] = [kCGImageDestinationPreserveGainMap: true]
        CGImageDestinationAddImageFromSource(destination, source, index, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw StereoError.couldNotSaveImage
        }
    }

    // MARK: - Wigglegram GIFs

    /// Treats an animated GIF as a wigglegram: the lens sweep is assumed to
    /// start at the leftmost view, so the first frame is the left eye. Most
    /// multi-frame wigglegrams "boomerang" (left → right → back), so the
    /// rightmost view is the middle frame; only 2-frame GIFs use the last.
    /// Returns nil for single-frame GIFs.
    private static func splitWigglegram(_ data: Data) throws -> SplitResult? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw StereoError.couldNotCreateImageSource
        }
        let count = CGImageSourceGetCount(source)
        guard count >= 2 else {
            return nil
        }

        let rightIndex = count > 2 ? count / 2 : count - 1
        guard let leftImage = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let rightImage = CGImageSourceCreateImageAtIndex(source, rightIndex, nil) else {
            throw StereoError.couldNotCreateImage
        }

        let leftURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("s2s_left_\(UUID().uuidString).png")
        let rightURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("s2s_right_\(UUID().uuidString).png")
        try writePNG(leftImage, to: leftURL)
        try writePNG(rightImage, to: rightURL)

        return SplitResult(leftURL: leftURL, rightURL: rightURL, baseline: nil, horizontalFOV: nil)
    }

    // MARK: - Anaglyph reconstruction

    /// Reconstructs a stereo pair from a color-multiplexed anaglyph. Each eye
    /// only kept the channels its filter passes, so full color can't be
    /// recovered. By default a matched greyscale pair is produced, which fuses
    /// comfortably; with greyscale off, each eye keeps its filtered channels in
    /// color (the through-the-glasses view), which preserves hue at the cost of
    /// retinal rivalry.
    private static func splitAnaglyph(_ data: Data, variant: AnaglyphVariant, greyscale: Bool = true) throws -> SplitResult {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, CGImageSourceGetPrimaryImageIndex(source), nil) else {
            throw StereoError.couldNotCreateImage
        }

        let width = image.width
        let height = image.height
        let pixels = try rgbaPixels(of: image)
        let (leftWeights, rightWeights) = variant.weights

        var leftPixels = [UInt8](repeating: 255, count: width * height * 4)
        var rightPixels = [UInt8](repeating: 255, count: width * height * 4)
        for i in 0..<(width * height) {
            let red = pixels[i * 4]
            let green = pixels[i * 4 + 1]
            let blue = pixels[i * 4 + 2]
            if greyscale {
                let left = UInt8(min(255, Double(red) * leftWeights.r + Double(green) * leftWeights.g + Double(blue) * leftWeights.b))
                let right = UInt8(min(255, Double(red) * rightWeights.r + Double(green) * rightWeights.g + Double(blue) * rightWeights.b))
                leftPixels[i * 4] = left
                leftPixels[i * 4 + 1] = left
                leftPixels[i * 4 + 2] = left
                rightPixels[i * 4] = right
                rightPixels[i * 4 + 1] = right
                rightPixels[i * 4 + 2] = right
            } else {
                leftPixels[i * 4] = leftWeights.r > 0 ? red : 0
                leftPixels[i * 4 + 1] = leftWeights.g > 0 ? green : 0
                leftPixels[i * 4 + 2] = leftWeights.b > 0 ? blue : 0
                rightPixels[i * 4] = rightWeights.r > 0 ? red : 0
                rightPixels[i * 4 + 1] = rightWeights.g > 0 ? green : 0
                rightPixels[i * 4 + 2] = rightWeights.b > 0 ? blue : 0
            }
        }

        let leftURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("s2s_left_\(UUID().uuidString).png")
        let rightURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("s2s_right_\(UUID().uuidString).png")
        try writePNG(try imageFromRGBA(leftPixels, width: width, height: height), to: leftURL)
        try writePNG(try imageFromRGBA(rightPixels, width: width, height: height), to: rightURL)

        return SplitResult(leftURL: leftURL, rightURL: rightURL, baseline: nil, horizontalFOV: nil)
    }
    
    private static func readUInt16(from data: Data, at offset: Int, littleEndian: Bool) -> UInt16 {
        guard offset + 2 <= data.count else { return 0 }
        let bytes = data.subdata(in: offset..<(offset + 2))
        if littleEndian {
            return UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
        } else {
            return (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
        }
    }
    
    private static func readUInt16BE(from data: Data, at offset: Int) -> UInt16 {
        return readUInt16(from: data, at: offset, littleEndian: false)
    }
    
    private static func readUInt32(from data: Data, at offset: Int, littleEndian: Bool) -> UInt32 {
        guard offset + 4 <= data.count else { return 0 }
        let bytes = data.subdata(in: offset..<(offset + 4))
        if littleEndian {
            return UInt32(bytes[0]) | (UInt32(bytes[1]) << 8) |
            (UInt32(bytes[2]) << 16) | (UInt32(bytes[3]) << 24)
        } else {
            return (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16) |
            (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
        }
    }
    
    private static func readUInt32BE(from data: Data, at offset: Int) -> UInt32 {
        return readUInt32(from: data, at: offset, littleEndian: false)
    }
    
    private static func readRational(from data: Data, at offset: Int, littleEndian: Bool) -> Double {
        let numerator = readUInt32(from: data, at: offset, littleEndian: littleEndian)
        let denominator = readUInt32(from: data, at: offset + 4, littleEndian: littleEndian)
        guard denominator != 0 && denominator != 0xFFFFFFFF else { return 0.0 }
        return Double(numerator) / Double(denominator)
    }
    
    private struct IndividualImage {
        let imageData: Data
        let imageAttribute: UInt32
        let imageSize: UInt32
        let imageDataOffset: UInt32
        let mpIndividualNum: UInt32?
        let baseViewpointNum: UInt32?
        let baselineLength: Double?
    }
    
    enum StereoError: LocalizedError {
        case unsupportedFormat
        case couldNotCreateImageSource
        case couldNotCreateImage
        case imageTooSmall
        case couldNotCropImage
        case couldNotGetImageProperties
        case couldNotGetImageType
        case couldNotCreateDestination
        case couldNotSaveImage
        case couldNotCreateContext
        case couldNotRecoverDepth
        case invalidMPOStructure
        case invalidJPSStructure
        case unsupportedJPSType(String)
        case invalidImageData
        case noImagesFound
        case invalidImageIndices
        
        var errorDescription: String? {
            switch self {
            case .unsupportedFormat:
                return "Unsupported image format"
            case .couldNotCreateImageSource:
                return "Could not create image source"
            case .couldNotCreateImage:
                return "Could not create image"
            case .imageTooSmall:
                return "Image too small to split"
            case .couldNotCropImage:
                return "Could not crop image"
            case .couldNotGetImageProperties:
                return "Could not get image properties"
            case .couldNotGetImageType:
                return "Could not get image type"
            case .couldNotCreateDestination:
                return "Could not create image destination"
            case .couldNotSaveImage:
                return "Could not save image"
            case .couldNotCreateContext:
                return "Could not create drawing context"
            case .couldNotRecoverDepth:
                return "Could not recover depth from autostereogram"
            case .invalidMPOStructure:
                return "Invalid MPO file structure"
            case .invalidJPSStructure:
                return "Invalid JPS file structure"
            case .unsupportedJPSType(let type):
                return "Unsupported JPS type: \(type)"
            case .invalidImageData:
                return "Invalid image data"
            case .noImagesFound:
                return "No images found in file"
            case .invalidImageIndices:
                return "Invalid image indices for stereo pair"
            }
        }
    }
}
