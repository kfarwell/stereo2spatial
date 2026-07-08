import Hummingbird

struct AppRequestContext: RequestContext {
    var coreContext: CoreRequestContextStorage

    init(source: Source) {
        self.coreContext = .init(source: source)
    }
    
    var maxUploadSize: Int { appConfig.maxUploadSize }
}