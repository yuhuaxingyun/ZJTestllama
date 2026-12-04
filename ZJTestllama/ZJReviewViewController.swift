import UIKit

final class ZJReviewViewController: UIViewController {
    private let networkStatus = UILabel()
    private var networkObserverID: UUID?
    private let input = UITextView()
    private let submitButton = UIButton(type: .system)
    private let status = UILabel()
    private let detail = UILabel()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let reviewEngine = ZJGuardReviewEngine.shared

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "文本审核"
        view.backgroundColor = .systemBackground

        let heading = UILabel()
        heading.text = "输入要审核的文本"
        heading.font = .preferredFont(forTextStyle: .title2)
        input.font = .preferredFont(forTextStyle: .body)
        input.layer.borderColor = UIColor.separator.cgColor
        input.layer.borderWidth = 1
        input.layer.cornerRadius = 10
        input.textContainerInset = UIEdgeInsets(top: 12, left: 8, bottom: 12, right: 8)
        input.heightAnchor.constraint(greaterThanOrEqualToConstant: 150).isActive = true
        submitButton.setTitle("审核文本", for: .normal)
        submitButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        submitButton.isEnabled = false
        submitButton.addTarget(self, action: #selector(review), for: .touchUpInside)
        status.font = .preferredFont(forTextStyle: .headline)
        status.numberOfLines = 0
        status.text = "正在检查本地模型…"
        detail.font = .preferredFont(forTextStyle: .body)
        detail.textColor = .secondaryLabel
        detail.numberOfLines = 0
        detail.text = "审核在设备本地进行。仅 Safe 放行。"
        networkStatus.text = ZJNetworkStatus.checking.text
        networkStatus.font = .preferredFont(forTextStyle: .subheadline)
        networkStatus.textColor = .secondaryLabel
        spinner.startAnimating()

        let row = UIStackView(arrangedSubviews: [submitButton, spinner])
        row.axis = .horizontal
        row.spacing = 12
        row.alignment = .center
        let stack = UIStackView(arrangedSubviews: [heading, networkStatus, input, row, status, detail])
        stack.axis = .vertical
        stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 24)
        ])

        networkObserverID = ZJModelDownloadManager.shared.observeNetworkStatus { [weak self] status in
            self?.networkStatus.text = status.text
            self?.networkStatus.textColor = status == .offline ? .systemRed : .secondaryLabel
        }

        guard #available(iOS 16.4, *) else {
            spinner.stopAnimating()
            status.text = "此系统版本使用服务端审核"
            detail.text = "服务端审核接口尚未配置，审核暂不可用。"
            return
        }

        reviewEngine.prepare(progress: { [weak self] received, total, waiting, stage in
            let progressText = zjModelProgressText(received: received, total: total)
            if stage == ZJModelDownloadManager.offlineMessage {
                self?.status.text = "\(stage)\n\(progressText)"
            } else if received >= total, total > 0 {
                self?.status.text = "下载完成，正在校验模型…\n\(progressText)"
            } else if waiting {
                self?.status.text = "进入前台 5 秒后开始或续传模型…\n\(progressText)"
            } else if received == 0 {
                self?.status.text = "\(stage)\n\(progressText)"
            } else {
                self?.status.text = "正在下载模型…\n\(progressText)"
            }
        }, loading: { [weak self] in
            self?.status.text = "模型已校验，正在加载…"
        }) { [weak self] result in
            guard let self else { return }
            self.spinner.stopAnimating()
            switch result {
            case .success:
                self.submitButton.isEnabled = true
                self.status.text = "模型已就绪"
                self.status.textColor = .secondaryLabel
            case .failure(let error):
                self.status.text = "模型未就绪，已拦截"
                self.status.textColor = .systemRed
                self.detail.text = error.localizedDescription
            }
        }
    }

    @objc private func review() {
        let text = input.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            status.text = "请输入文本"
            return
        }
        guard text.utf8.count <= 4_000 else {
            status.text = "文本过长"
            detail.text = "请缩短至 4,000 字节以内。"
            return
        }
        input.resignFirstResponder()
        submitButton.isEnabled = false
        spinner.startAnimating()
        status.text = "正在本地审核…"
        status.textColor = .label
        detail.text = nil
        reviewEngine.review(text) { [weak self] result in
            guard let self else { return }
            self.spinner.stopAnimating()
            self.submitButton.isEnabled = true
            switch result {
            case .success(let decision):
                self.status.text = decision.allowed ? "审核通过，可放行" : "已拦截"
                self.status.textColor = decision.allowed ? .systemGreen : .systemRed
                self.detail.text = "级别：\(decision.safety.rawValue)\n类别：\(decision.categories.map(\.rawValue).joined(separator: "、"))"
                // A future remote submission must require decision.allowed.
            case .failure(let error):
                self.status.text = "审核不可用，已拦截"
                self.status.textColor = .systemRed
                self.detail.text = error.localizedDescription
            }
        }
    }

    deinit {
        if let networkObserverID {
            ZJModelDownloadManager.shared.removeNetworkObserver(networkObserverID)
        }
    }
}
