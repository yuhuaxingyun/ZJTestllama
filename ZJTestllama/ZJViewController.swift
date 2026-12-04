import UIKit

func zjModelProgressText(received: Int64, total: Int64) -> String {
    let downloadedMB = Double(received) / 1_000_000
    let totalMB = Double(total) / 1_000_000
    let percentage = total > 0 ? min(100, Double(received) / Double(total) * 100) : 0
    return String(format: "已下载 %.1f MB / 总大小 %.1f MB（%.1f%%）", downloadedMB, totalMB, percentage)
}

final class ZJViewController: UIViewController {
    private let networkStatus = UILabel()
    private var networkObserverID: UUID?
    private let modelStatus = UILabel()
    private let modelProgress = UIProgressView(progressViewStyle: .default)
    private let modelSize = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "首页"
        view.backgroundColor = .systemBackground

        let heading = UILabel()
        heading.text = "文本风控"
        heading.font = .preferredFont(forTextStyle: .largeTitle)

        let description = UILabel()
        description.text = "使用设备上的 Qwen3Guard 模型审核文本。"
        description.font = .preferredFont(forTextStyle: .body)
        description.textColor = .secondaryLabel
        description.numberOfLines = 0

        networkStatus.text = ZJNetworkStatus.checking.text
        networkStatus.font = .preferredFont(forTextStyle: .subheadline)
        networkStatus.textColor = .secondaryLabel

        modelStatus.text = "正在检查本地模型…"
        modelStatus.font = .preferredFont(forTextStyle: .headline)
        modelStatus.numberOfLines = 0
        modelProgress.progress = 0
        modelSize.font = .preferredFont(forTextStyle: .subheadline)
        modelSize.textColor = .secondaryLabel
        modelSize.numberOfLines = 0

        let openButton = UIButton(type: .system)
        openButton.setTitle("进入文本审核", for: .normal)
        openButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        openButton.addTarget(self, action: #selector(openReview), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [heading, description, networkStatus, modelStatus, modelProgress, modelSize, openButton])
        stack.axis = .vertical
        stack.spacing = 20
        stack.alignment = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 32)
        ])

        networkObserverID = ZJModelDownloadManager.shared.observeNetworkStatus { [weak self] status in
            self?.networkStatus.text = status.text
            self?.networkStatus.textColor = status == .offline ? .systemRed : .secondaryLabel
        }

        guard #available(iOS 16.4, *) else {
            modelStatus.text = "此系统版本使用服务端审核"
            modelSize.text = "服务端审核接口尚未配置。"
            modelProgress.isHidden = true
            return
        }

        ZJGuardReviewEngine.shared.observeModel(progress: { [weak self] received, total, waiting, stage in
            guard let self else { return }
            self.modelSize.text = zjModelProgressText(received: received, total: total)
            self.modelProgress.progress = total > 0 ? Float(received) / Float(total) : 0
            if stage == ZJModelDownloadManager.offlineMessage {
                self.modelStatus.text = stage
            } else if received >= total, total > 0 {
                self.modelStatus.text = "下载完成，正在校验模型…"
            } else if waiting {
                self.modelStatus.text = "进入前台 5 秒后开始或续传模型…"
            } else if received == 0 {
                self.modelStatus.text = stage
            } else {
                self.modelStatus.text = "正在下载模型…"
            }
        }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let path):
                let size = Int64((try? URL(fileURLWithPath: path).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                self.modelSize.text = zjModelProgressText(received: size, total: size)
                self.modelProgress.progress = 1
                self.modelStatus.text = "模型已下载并校验，可进入审核页"
                self.modelStatus.textColor = .systemGreen
            case .failure(let error):
                self.modelStatus.text = "模型下载失败：\(error.localizedDescription)"
                self.modelStatus.textColor = .systemRed
            }
        }
    }

    @objc private func openReview() {
        navigationController?.pushViewController(ZJReviewViewController(), animated: true)
    }

    deinit {
        if let networkObserverID {
            ZJModelDownloadManager.shared.removeNetworkObserver(networkObserverID)
        }
    }
}

