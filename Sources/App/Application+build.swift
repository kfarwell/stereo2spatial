import Foundation
import Hummingbird
import Logging
import NIOCore
import NIOHTTP1

public protocol AppArguments {
    var hostname: String { get }
    var port: Int { get }
    var logLevel: Logger.Level? { get }
}

struct AppConfig {
    let uploadSecret: String?
    let prioritySecret: String?
    let maxUploadSize: Int
    /// Hosts the server may fetch images from (`DOWNLOAD_ALLOWED_HOSTS`,
    /// comma-separated). Empty (the default) disables remote URL fetching.
    let allowedDownloadHosts: Set<String>

    init() {
        let env = Environment()
        self.uploadSecret = env.get("UPLOAD_SECRET")
        self.prioritySecret = env.get("PRIORITY_SECRET")
        self.maxUploadSize = Int(env.get("MAX_UPLOAD_SIZE") ?? "") ?? 52428800
        self.allowedDownloadHosts = Set(
            (env.get("DOWNLOAD_ALLOWED_HOSTS") ?? "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                .filter { !$0.isEmpty }
        )
    }
}

let appConfig = AppConfig()

let queueManager = QueueManager()

///  Build application
/// - Parameter arguments: application arguments
public func buildApplication(_ arguments: some AppArguments) async throws -> some ApplicationProtocol {
    let environment = Environment()
    let logger = {
        var logger = Logger(label: "stereo2spatial")
        logger.logLevel =
            arguments.logLevel ??
            environment.get("LOG_LEVEL").flatMap { Logger.Level(rawValue: $0) } ??
            .info
        return logger
    }()
    
    let port = resolvePort(arguments.port, hostname: arguments.hostname, logger: logger)
    let router = buildRouter()
    let app = Application(
        router: router,
        configuration: .init(
            address: .hostname(arguments.hostname, port: port),
            serverName: "stereo2spatial"
        ),
        logger: logger
    )
    return app
}

/// Return the requested port, or the next available port if it is already in use
func resolvePort(_ requestedPort: Int, hostname: String, logger: Logger) -> Int {
    for candidate in requestedPort..<(requestedPort + 100) {
        if isPortAvailable(candidate, hostname: hostname) {
            if candidate != requestedPort {
                logger.notice("Port \(requestedPort) is in use, using port \(candidate) instead")
            }
            return candidate
        }
    }
    // no free port found in range; let the server surface the bind error
    return requestedPort
}

private func isPortAvailable(_ port: Int, hostname: String) -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return true }
    defer { close(fd) }

    // match the server's SO_REUSEADDR so ports in TIME_WAIT aren't skipped
    var reuse: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(port).bigEndian
    if inet_pton(AF_INET, hostname, &addr.sin_addr) != 1 {
        addr.sin_addr.s_addr = INADDR_ANY
    }

    let result = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    return result == 0
}

/// Build router
func buildRouter() -> Router<AppRequestContext> {
    let router = Router(context: AppRequestContext.self)
    // Add middleware
    router.addMiddleware {
        // logging middleware
        LogRequestsMiddleware(.info)
        // file middleware for serving static files. Tell browsers to revalidate
        // text assets (HTML/CSS/JS) so edits aren't masked by a stale cache.
        FileMiddleware("./public/", cacheControl: .init([(.text, [.noCache])]))
    }
    // Root endpoint - serve upload form if no upload secret required
    router.get("/") { request, context in
        if appConfig.uploadSecret != nil {
            return Response(status: .forbidden)
        }
        
        return Response(status: .movedPermanently, headers: [.location: "/upload.html"])
    }

    // Add routes from controllers
    let convertController = ConvertController(queueManager: queueManager, appConfig: appConfig)
    convertController.addRoutes(to: router)

    return router
}


