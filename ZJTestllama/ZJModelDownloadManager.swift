import Alamofire
import CryptoKit
import Foundation
import Network

/// 设备当前使用的网络连接；不表示模型服务器一定可访问。
enum ZJNetworkStatus {
    case checking, offline, wifi, cellular, wired, other

    var text: String {
        switch self {
        case .checking: return "网络状态：正在检测…"
        case .offline: return "网络状态：无网络连接"
        case .wifi: return "网络状态：Wi-Fi 已连接"
        case .cellular: return "网络状态：蜂窝网络已连接"
        case .wired: return "网络状态：有线网络已连接"
        case .other: return "网络状态：已连接"
        }
    }
}

enum ZJModelDownloadError: LocalizedError {
    case insufficientSpace
    case invalidDownload
    case invalidRange
    case serverStatus(Int)
    case connectionTimedOut(String)

    var errorDescription: String? {
        switch self {
        case .insufficientSpace:
            return "手机可用空间不足 10 GB，未下载模型。"
        case .invalidDownload:
            return "模型文件不完整或 SHA-256 校验失败，无法使用。"
        case .invalidRange:
            return "服务器返回的续传范围不正确，无法继续下载。"
        case .serverStatus(let code):
            return "模型下载服务器返回 HTTP \(code)。"
        case .connectionTimedOut(let stage):
            return "30 秒内未收到模型数据。最后状态：\(stage)。请检查手机到该服务器的连接。"
        }
    }
}

/// App 进入前台 5 秒后自动下载；临时文件完整校验后才移动到正式路径。
final class ZJModelDownloadManager {
    static let shared = ZJModelDownloadManager()
    static let offlineMessage = "当前无网络，等待连接恢复…"

    private static let fileName = "Qwen3Guard-Gen-0.6B.Q4_K_M.gguf"
    private static let expectedSize: Int64 = 484_220_416
    private static let expectedSHA256 = "2e73a1411746e6dbd8a71b4d22dc66369044283f433b81ed6e4006cab4af9859"
    private static let minimumFreeSpace: Int64 = 10_000_000_000
    private static let downloadURL = URL(
        string: "https://huggingface.co/mradermacher/Qwen3Guard-Gen-0.6B-GGUF/resolve/main/Qwen3Guard-Gen-0.6B.Q4_K_M.gguf"
    )!

    private let queue = DispatchQueue(label: "Qwen3Guard.model-download", qos: .utility)
    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "Qwen3Guard.network-monitor", qos: .utility)
    private var hasNetworkStatus = false
    private var isNetworkAvailable = false
    private var networkStatus: ZJNetworkStatus = .checking
    private var networkObservers: [UUID: (ZJNetworkStatus) -> Void] = [:]
    private var isForeground = false
    private var foregroundDelayPassed = false
    private var activationID = 0
    private var completedPath: String?
    private var request: DataStreamRequest?
    private var requestID: UUID?
    private var fileHandle: FileHandle?
    private var downloadedBytes: Int64 = 0
    private var lastReportedBytes: Int64 = -1
    private var requestedOffset: Int64 = 0
    private var responseAccepted = false
    private var connectionStep = "尚未发起网络请求"
    private var completions: [(Result<String, Error>) -> Void] = []
    private var progressHandlers: [(Int64, Int64, Bool, String) -> Void] = []

    private lazy var session: Session = {
        let configuration = URLSessionConfiguration.default
        configuration.timeoutIntervalForRequest = 60
        return Session(configuration: configuration, startRequestsImmediately: false)
    }()

    private init() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            self?.queue.async { [weak self] in
                self?.updateNetworkPath(path)
            }
        }
        pathMonitor.start(queue: monitorQueue)
    }

    /// 注册后立即返回当前网络状态；之后网络变化时继续通知。回调在主线程。
    @discardableResult
    func observeNetworkStatus(_ handler: @escaping (ZJNetworkStatus) -> Void) -> UUID {
        let id = UUID()
        queue.async {
            self.networkObservers[id] = handler
            let status = self.networkStatus
            DispatchQueue.main.async { handler(status) }
        }
        return id
    }

    func removeNetworkObserver(_ id: UUID) {
        queue.async { self.networkObservers.removeValue(forKey: id) }
    }

    private func updateNetworkPath(_ path: NWPath) {
        let available = path.status == .satisfied
        let newStatus: ZJNetworkStatus
        if !available {
            newStatus = .offline
        } else if path.usesInterfaceType(.wifi) {
            newStatus = .wifi
        } else if path.usesInterfaceType(.cellular) {
            newStatus = .cellular
        } else if path.usesInterfaceType(.wiredEthernet) {
            newStatus = .wired
        } else {
            newStatus = .other
        }
        if networkStatus != newStatus {
            networkStatus = newStatus
            let handlers = Array(networkObservers.values)
            DispatchQueue.main.async { handlers.forEach { $0(newStatus) } }
        }
        let changed = !hasNetworkStatus || isNetworkAvailable != available
        hasNetworkStatus = true
        isNetworkAvailable = available
        guard changed else { return }
        if available {
            if isForeground, foregroundDelayPassed {
                startIfNeeded()
            } else {
                reportProgress(force: true, waiting: isForeground)
            }
        } else {
            pause()
            connectionStep = Self.offlineMessage
            reportProgress(force: true)
        }
    }

    /// 由 ZJSceneDelegate 在场景激活和离开前台时调用。
    func setForeground(_ foreground: Bool) {
        queue.async {
            guard self.isForeground != foreground else { return }
            self.isForeground = foreground
            if foreground {
                self.activationID += 1
                let activation = self.activationID
                self.foregroundDelayPassed = false
                if !self.isNetworkAvailable {
                    self.connectionStep = self.hasNetworkStatus ? Self.offlineMessage : "正在检测网络连接…"
                }
                self.reportProgress(force: true, waiting: self.isNetworkAvailable)
                self.queue.asyncAfter(deadline: .now() + 5) {
                    guard self.isForeground, self.activationID == activation else { return }
                    self.foregroundDelayPassed = true
                    self.startIfNeeded()
                }
            } else {
                self.activationID += 1
                self.foregroundDelayPassed = false
                self.pause()
            }
        }
    }

    func ensureModel(
        progress: @escaping (Int64, Int64, Bool, String) -> Void,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        queue.async {
            do {
                if let path = self.completedPath, FileManager.default.fileExists(atPath: path) {
                    DispatchQueue.main.async { completion(.success(path)) }
                    return
                }
                let destination = try self.modelURL()
                if FileManager.default.fileExists(atPath: destination.path) {
                    if (try? Self.isValidModel(at: destination)) == true {
                        self.completedPath = destination.path
                        DispatchQueue.main.async { completion(.success(destination.path)) }
                        return
                    }
                    try FileManager.default.removeItem(at: destination)
                }

                self.completions.append(completion)
                self.progressHandlers.append(progress)
                if self.request != nil {
                    self.reportProgress(force: true)
                } else if self.foregroundDelayPassed {
                    self.startIfNeeded()
                } else {
                    let partial = destination.appendingPathExtension("part")
                    self.downloadedBytes = Int64((try? partial.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                    if !self.isNetworkAvailable {
                        self.connectionStep = self.hasNetworkStatus ? Self.offlineMessage : "正在检测网络连接…"
                    }
                    self.reportProgress(force: true, waiting: self.isNetworkAvailable)
                }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    private func startIfNeeded() {
        guard isForeground, foregroundDelayPassed, request == nil else { return }
        do {
            if let path = completedPath, FileManager.default.fileExists(atPath: path) { return }
            let destination = try modelURL()
            if FileManager.default.fileExists(atPath: destination.path) {
                if (try? Self.isValidModel(at: destination)) == true {
                    completedPath = destination.path
                    finish(.success(destination.path))
                    return
                }
                try FileManager.default.removeItem(at: destination)
            }
            let partial = destination.appendingPathExtension("part")
            var offset: Int64 = 0
            if FileManager.default.fileExists(atPath: partial.path) {
                offset = Int64(try partial.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                if offset > Self.expectedSize {
                    try FileManager.default.removeItem(at: partial)
                    offset = 0
                }
            }

            downloadedBytes = offset
            if offset == Self.expectedSize {
                try finishPartialFile(partial, destination: destination)
                return
            }

            guard isNetworkAvailable else {
                connectionStep = hasNetworkStatus ? Self.offlineMessage : "正在检测网络连接…"
                reportProgress(force: true)
                return
            }

            let available = try destination.deletingLastPathComponent()
                .resourceValues(forKeys: [.volumeAvailableCapacityKey])
                .volumeAvailableCapacity
            guard let available, Int64(available) >= Self.minimumFreeSpace else {
                throw ZJModelDownloadError.insufficientSpace
            }

            if !FileManager.default.fileExists(atPath: partial.path) {
                guard FileManager.default.createFile(atPath: partial.path, contents: nil) else {
                    throw ZJModelDownloadError.invalidDownload
                }
            }
            let handle = try FileHandle(forWritingTo: partial)
            try handle.seek(toOffset: UInt64(offset))
            fileHandle = handle
            requestedOffset = offset
            responseAccepted = false
            connectionStep = "正在请求 huggingface.co"

            var headers: HTTPHeaders = ["Accept-Encoding": "identity"]
            if offset > 0 {
                headers.add(name: "Range", value: "bytes=\(offset)-")
            }
            let id = UUID()
            let resumeOffset = offset
            let stream = session.streamRequest(Self.downloadURL, headers: headers, shouldAutomaticallyResume: false)
            stream.redirect(using: Redirector.modify { [weak self] _, redirected, _ in
                var redirected = redirected
                redirected.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                if resumeOffset > 0 {
                    redirected.setValue("bytes=\(resumeOffset)-", forHTTPHeaderField: "Range")
                }
                let host = redirected.url?.host ?? "下载服务器"
                self?.queue.async {
                    guard self?.requestID == id else { return }
                    self?.connectionStep = "正在连接 \(host)"
                    self?.reportProgress(force: true)
                }
                return redirected
            })
            stream.onURLSessionTaskCreation(on: queue) { [weak self] createdTask in
                guard let self, self.requestID == id else { return }
                let host = createdTask.originalRequest?.url?.host ?? "下载服务器"
                self.connectionStep = "网络任务已启动，正在连接 \(host)"
                self.reportProgress(force: true)
            }
            stream.onHTTPResponse(on: queue) { [weak self] response, completionHandler in
                guard let self else {
                    completionHandler(.cancel)
                    return
                }
                guard self.requestID == id else {
                    completionHandler(.cancel)
                    return
                }
                self.connectionStep = "\(response.url?.host ?? "服务器") 已返回 HTTP \(response.statusCode)，等待文件数据"
                self.reportProgress(force: true)
                completionHandler(self.accept(response, requestID: id))
            }
            stream.responseStream(on: queue) { [weak self] event in
                self?.handle(event, requestID: id)
            }
            request = stream
            requestID = id
            reportProgress(force: true)
            stream.resume()

            // 系统请求超时不一定覆盖所有连接等待状态；无新数据时主动终止。
            let startingOffset = offset
            queue.asyncAfter(deadline: .now() + 30) {
                guard self.requestID == id, self.downloadedBytes == startingOffset else { return }
                self.fail(ZJModelDownloadError.connectionTimedOut(self.connectionStep))
            }
        } catch {
            closeFile()
            finish(.failure(error))
        }
    }

    private func pause() {
        let currentRequest = request
        request = nil
        requestID = nil
        currentRequest?.cancel()
        closeFile()
        responseAccepted = false
        // 保留 .part 和等待中的回调；再次进入前台会从文件长度继续。
    }

    private func fail(_ error: Error) {
        let currentRequest = request
        request = nil
        requestID = nil
        currentRequest?.cancel()
        closeFile()
        finish(.failure(error))
    }

    private func closeFile() {
        try? fileHandle?.close()
        fileHandle = nil
    }

    private func finish(_ result: Result<String, Error>) {
        request = nil
        requestID = nil
        closeFile()
        let callbacks = completions
        completions.removeAll()
        progressHandlers.removeAll()
        DispatchQueue.main.async {
            callbacks.forEach { $0(result) }
        }
    }

    private func reportProgress(force: Bool = false, waiting: Bool = false) {
        if !force, downloadedBytes != Self.expectedSize,
           downloadedBytes - lastReportedBytes < 1_000_000 { return }
        lastReportedBytes = downloadedBytes
        let received = downloadedBytes
        let stage = connectionStep
        let handlers = progressHandlers
        DispatchQueue.main.async {
            handlers.forEach { $0(received, Self.expectedSize, waiting, stage) }
        }
    }

    private func modelURL() throws -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let directory = support.appendingPathComponent("Qwen3Guard", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutableDirectory = directory
        try mutableDirectory.setResourceValues(values)
        return directory.appendingPathComponent(Self.fileName)
    }

    private func finishPartialFile(_ partial: URL, destination: URL) throws {
        guard isForeground else { return }
        guard try Self.isValidModel(at: partial) else {
            try? FileManager.default.removeItem(at: partial)
            throw ZJModelDownloadError.invalidDownload
        }
        try FileManager.default.moveItem(at: partial, to: destination)
        finish(.success(destination.path))
    }

    private static func isValidModel(at url: URL) throws -> Bool {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        guard Int64(size ?? 0) == expectedSize else { return false }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined() == expectedSHA256
    }

    private static func contentRange(_ value: String) -> (start: Int64, total: Int64)? {
        let parts = value.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bytes" else { return nil }
        let rangeAndTotal = parts[1].split(separator: "/")
        guard rangeAndTotal.count == 2 else { return nil }
        let bounds = rangeAndTotal[0].split(separator: "-")
        guard bounds.count == 2,
              let start = Int64(bounds[0]),
              let end = Int64(bounds[1]),
              let total = Int64(rangeAndTotal[1]),
              start <= end, end < total else { return nil }
        return (start, total)
    }

    private func accept(_ response: HTTPURLResponse, requestID id: UUID) -> Request.ResponseDisposition {
        guard requestID == id else { return .cancel }
        do {
            switch response.statusCode {
            case 200:
                if requestedOffset > 0 {
                    guard let handle = fileHandle else { throw ZJModelDownloadError.invalidDownload }
                    try handle.truncate(atOffset: 0)
                    try handle.seek(toOffset: 0)
                    downloadedBytes = 0
                    reportProgress(force: true)
                }
            case 206:
                guard let header = response.value(forHTTPHeaderField: "Content-Range"),
                      let range = Self.contentRange(header),
                      range.start == requestedOffset,
                      range.total == Self.expectedSize else {
                    throw ZJModelDownloadError.invalidRange
                }
            default:
                throw ZJModelDownloadError.serverStatus(response.statusCode)
            }
            responseAccepted = true
            return .allow
        } catch {
            fail(error)
            return .cancel
        }
    }

    private func handle(_ event: DataStreamRequest.Stream<Data, Never>, requestID id: UUID) {
        guard requestID == id else { return }
        switch event.event {
        case .stream(.success(let data)):
            guard responseAccepted, let handle = fileHandle else { return }
            do {
                try handle.write(contentsOf: data)
                downloadedBytes += Int64(data.count)
                guard downloadedBytes <= Self.expectedSize else {
                    throw ZJModelDownloadError.invalidDownload
                }
                reportProgress()
            } catch {
                fail(error)
            }
        case .stream(.failure):
            break
        case .complete(let completion):
            request = nil
            requestID = nil
            closeFile()
            if let error = completion.error {
                finish(.failure(error))
                return
            }
            guard responseAccepted, downloadedBytes == Self.expectedSize else {
                finish(.failure(ZJModelDownloadError.invalidDownload))
                return
            }
            guard isForeground else { return }
            do {
                let destination = try modelURL()
                try finishPartialFile(destination.appendingPathExtension("part"), destination: destination)
            } catch {
                finish(.failure(error))
            }
        }
    }
}
