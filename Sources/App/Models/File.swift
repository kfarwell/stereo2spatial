import Foundation
import Hummingbird
import MultipartKit

/// A file uploaded via multipart form data
struct File: MultipartPartConvertible, Decodable {
    let data: Data
    let filename: String
    
    var multipart: MultipartPart? { nil }
    
    init?(multipart: MultipartPart) {
        self.data = Data(buffer: multipart.body)
        // Extract filename from content-disposition header
        guard let contentDisposition = multipart.headers["content-disposition"].first,
              let filenameRange = contentDisposition.range(of: "filename=\""),
              let endQuote = contentDisposition[filenameRange.upperBound...].firstIndex(of: "\"") else {
            return nil
        }
        self.filename = String(contentDisposition[filenameRange.upperBound..<endQuote])
    }
}