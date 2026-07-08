import Foundation

/// Form data for image conversion requests
struct ConvertForm: Decodable {
    let stereo: File?
    let left: File?
    let right: File?
    let baseline: String?
    let fov: String?
    let disparity: String?
    let type: String?
    let half: String?
    let greyscale: String?
    let colors: String?
    let depth: String?
    let period: String?
    let vergence: String?
    let strip: String?
}