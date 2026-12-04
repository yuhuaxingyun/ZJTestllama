# 本地文本风控示例

这是一个 UIKit 示例：在 iOS 16.4 及以上的设备上，通过 llama.cpp 运行 Qwen3Guard-Gen-0.6B 的 Q4_K_M GGUF 模型，在本地审核输入文本。审核文本不会上传；项目目前也没有文本发送功能，界面中的“放行”仅表示审核结果。

## 运行

1. 打开 `ZJTestllama.xcworkspace`，选择 iPhone 设备并运行。
2. App 进入前台满 5 秒后，在有网络连接且设备可用空间达到 10 GB 时自动下载模型，无需先进入审核页。模型约 484 MB，请为首次下载预留时间。
3. 等待首页显示“模型已下载并校验”，进入“文本审核”页面。模型加载完成后，输入文本并点击“审核文本”。单次输入上限为 4,000 个 UTF-8 字节。

项目的最低部署版本为 iOS 15.0，但本地审核需要 iOS 16.4 或更新版本。iOS 15 至 16.3 的服务端审核接口尚未配置，因此这些版本暂时无法审核。

## 审核规则

只有模型明确返回 `Safety: Safe` 且 `Categories: None` 时，`decision.allowed` 才为 `true`。`Unsafe`、`Controversial`、其他类别、无法解析的输出及推理错误均不会放行。以后若加入文本发送功能，应仅在 `decision.allowed` 为 `true` 时发送。

审核在串行后台队列中执行。审核页取得已校验的模型文件并完成加载后，才启用“审核文本”按钮；下载失败、空间不足或模型加载失败时，按钮保持禁用。

## 模型下载与存储

- 模型来自 [mradermacher 的 GGUF 量化版本](https://huggingface.co/mradermacher/Qwen3Guard-Gen-0.6B-GGUF)，下载到 App 沙盒的 Application Support 目录。GGUF 文件不包含在项目中，也不会打包进 App。
- 断网时不会发起下载；下载中断网会暂停，连接恢复且 App 仍在前台时自动续传。App 离开前台会停止下载；再次进入前台满 5 秒后，从保留的 `.gguf.part` 文件尝试通过 HTTP Range 续传。App 被终止后，下次启动也会尝试续传。如果服务器忽略 Range 请求并返回完整文件，下载会从头开始。
- 首页和审核页显示已下载大小、总大小及百分比；首页另有进度条。已有有效模型时不会重复下载。下载完成后，只有文件大小和 SHA-256 均匹配，才会将临时文件移至正式 `.gguf` 路径。模型在 App 更新后保留，卸载 App 时删除。
- 模型文件大小为 `484,220,416` 字节，SHA-256 为 `2e73a1411746e6dbd8a71b4d22dc66369044283f433b81ed6e4006cab4af9859`。

## 依赖与主要代码

- `Vendor/llama.xcframework`：项目内的 llama.cpp iOS XCFramework。对应官方 `b12758` 版本；原始 zip 的 SHA-256 为 `85c88642de675f13fae54c02924b491e21077262c460ee957806563af3ab4abe`。
- Alamofire 5.12.2：通过 CocoaPods 集成，用于模型的流式下载。
- `ZJModelDownloadManager.swift`：网络状态、前台下载、续传、空间检查及文件校验。
- `ZJQwen3GuardReviewer.swift`：构造审核提示词、调用推理运行时并解析模型输出。提示词格式参考 [Qwen 官方模型](https://huggingface.co/Qwen/Qwen3Guard-Gen-0.6B) 的 `tokenizer_config.json` 用户输入模板。
- `ZJLlamaInferenceRuntime.c/h`：加载 GGUF 并通过 llama.cpp 执行推理。
- `ZJGuardReviewEngine.swift`：共享下载状态，在后台串行加载模型并执行审核。
- `ZJViewController.swift`、`ZJReviewViewController.swift`：首页进度和文本审核界面。
