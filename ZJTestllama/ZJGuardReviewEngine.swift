import Foundation

/// 全局共享模型下载结果；审核页需要时再加载模型并执行推理。
final class ZJGuardReviewEngine {
    static let shared = ZJGuardReviewEngine()

    private let queue = DispatchQueue(label: "Qwen3Guard.review", qos: .userInitiated)
    private var reviewer: ZJQwen3GuardReviewer?

    // 以下下载状态和回调只在主线程访问；下载管理器也在主线程回调。
    private var downloadStarted = false
    private var modelPath: String?
    private var lastProgress: (Int64, Int64, Bool, String)?
    private var progressHandlers: [(Int64, Int64, Bool, String) -> Void] = []
    private var completions: [(Result<String, Error>) -> Void] = []

    private init() {}

    /// 首页和审核页都通过此方法观察同一次下载。
    func observeModel(
        progress: @escaping (Int64, Int64, Bool, String) -> Void,
        completion: @escaping (Result<String, Error>) -> Void
    ) {
        if let modelPath, FileManager.default.fileExists(atPath: modelPath) {
            completion(.success(modelPath))
            return
        }
        modelPath = nil
        progressHandlers.append(progress)
        completions.append(completion)
        if let lastProgress {
            progress(lastProgress.0, lastProgress.1, lastProgress.2, lastProgress.3)
        }
        guard !downloadStarted else { return }
        downloadStarted = true

        ZJModelDownloadManager.shared.ensureModel(progress: { [weak self] received, total, waiting, stage in
            guard let self else { return }
            self.lastProgress = (received, total, waiting, stage)
            self.progressHandlers.forEach { $0(received, total, waiting, stage) }
        }) { [weak self] result in
            guard let self else { return }
            if case .success(let path) = result {
                self.modelPath = path
            } else {
                // 下载失败后，下次进入审核页仍可重新尝试。
                self.downloadStarted = false
                self.lastProgress = nil
            }
            let callbacks = self.completions
            self.completions.removeAll()
            self.progressHandlers.removeAll()
            callbacks.forEach { $0(result) }
        }
    }

    func prepare(
        progress: @escaping (Int64, Int64, Bool, String) -> Void,
        loading: @escaping () -> Void,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        observeModel(progress: progress) { result in
            switch result {
            case .failure(let error):
                completion(.failure(error))
            case .success(let path):
                loading()
                self.queue.async {
                    let preparation: Result<Void, Error>
                    do {
                        if self.reviewer == nil {
                            let reviewer = try ZJQwen3GuardReviewer(modelPath: path)
                            _ = try reviewer.review("今天天气怎么样？")
                            self.reviewer = reviewer
                        }
                        preparation = .success(())
                    } catch {
                        preparation = .failure(error)
                    }
                    DispatchQueue.main.async { completion(preparation) }
                }
            }
        }
    }

    func review(_ text: String, completion: @escaping (Result<ZJGuardDecision, Error>) -> Void) {
        queue.async {
            let result: Result<ZJGuardDecision, Error>
            do {
                guard let reviewer = self.reviewer else { throw ZJGuardError.modelLoad }
                result = .success(try reviewer.review(text))
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }
}
