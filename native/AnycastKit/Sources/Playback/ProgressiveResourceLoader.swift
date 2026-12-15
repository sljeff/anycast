import AVFoundation

/// AVFoundation and producer notifications are serialized here, independently of disk writes.
final class ProgressiveResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "anycast.audio.loader")
    private let handle: ProgressiveAudioHandle
    private let failure: @Sendable (String) -> Void
    private var observation: UUID?
    private var state = ProgressiveAudioHandle.Snapshot()
    private var drainScheduled = false
    private var pending: [ObjectIdentifier: Request] = [:]

    init(handle: ProgressiveAudioHandle, failure: @escaping @Sendable (String) -> Void) {
        self.handle = handle
        self.failure = failure
        super.init()
        observation = handle.observe { [weak self] snapshot in
            self?.queue.async { [weak self] in
                guard let self, self.state.error == nil else { return }
                self.state = snapshot
                self.scheduleDrain()
                if let error = snapshot.error { self.failure(error.localizedDescription) }
            }
        }
    }

    deinit { if let observation { handle.detach(observation) } }

    // Each request owns its cursor. A seek beyond the contiguous prefix parks only that request.
    struct Request {
        let token = UUID()
        var isCancelled: () -> Bool = { false }
        let info: (String, Int64, Bool) throws -> Void
        let offset: Int64
        let length: Int?
        let current: () -> Int64
        let respond: (Data) -> Void
        let finish: (Error?) -> Void
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        let data = request.dataRequest
        let item = Request(isCancelled: { request.isCancelled || request.isFinished }, info: { uti, length, complete in
            guard let info = request.contentInformationRequest else { return }
            if let allowed = info.allowedContentTypes, !allowed.contains(uti) { throw URLError(.cannotDecodeContentData) }
            info.contentType = uti
            info.contentLength = length
            info.isByteRangeAccessSupported = true
            info.isEntireLengthAvailableOnDemand = complete
        }, offset: data?.requestedOffset ?? 0,
           length: data?.requestsAllDataToEndOfResource == true ? nil : (data?.requestedLength ?? 0),
           current: { data?.currentOffset ?? 0 }, respond: { data?.respond(with: $0) }, finish: { error in
            guard !request.isCancelled, !request.isFinished else { return }
            if let error { request.finishLoading(with: error) } else { request.finishLoading() }
        })
        enqueue(item, id: ObjectIdentifier(request))
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest) {
        cancel(id: ObjectIdentifier(loadingRequest))
    }

    func cancel(id: ObjectIdentifier) { pending[id] = nil }

    func enqueue(_ request: Request, id: ObjectIdentifier) {
        pending[id] = request
        scheduleDrain()
    }

    private func scheduleDrain() {
        guard !drainScheduled, !pending.isEmpty else { return }
        drainScheduled = true
        queue.async { [weak self] in
            guard let self else { return }
            self.drainScheduled = false
            for (id, request) in self.pending { self.serve(request, id: id) }
        }
    }

    private func isActive(_ request: Request, id: ObjectIdentifier) -> Bool {
        guard pending[id]?.token == request.token else { return false }
        if request.isCancelled() {
            pending[id] = nil
            return false
        }
        return true
    }

    private func serve(_ request: Request, id: ObjectIdentifier) {
        guard isActive(request, id: id) else { return }
        do {
            if let error = state.error { throw error }
            guard let uti = state.uti else { return }
            try request.info(uti, state.length, state.complete)
            guard request.offset >= 0, request.current() >= request.offset else { throw URLError(.badURL) }
            var end = state.length
            if let length = request.length {
                guard length >= 0 else { throw URLError(.badURL) }
                let sum = request.offset.addingReportingOverflow(Int64(length))
                if !sum.overflow { end = min(end, sum.partialValue) }
            }
            let available = min(state.written, end)
            // Yield to cancellation and other seeks after at most 256 KiB per request.
            for _ in 0..<2 {
                guard isActive(request, id: id) else { return }
                if request.current() >= available { break }
                let offset = request.current()
                let count = Int(min(128 * 1024, available - offset))
                let bytes = try handle.read(offset: offset, count: count)
                guard isActive(request, id: id) else { return }
                request.respond(bytes)
                guard request.current() > offset else { throw URLError(.cannotDecodeContentData) }
            }
            guard isActive(request, id: id) else { return }
            if request.current() < available { scheduleDrain() }
            guard request.current() >= end else { return }
            pending[id] = nil
            request.finish(nil)
        } catch {
            guard isActive(request, id: id) else { return }
            pending[id] = nil
            request.finish(error)
        }
    }
}
