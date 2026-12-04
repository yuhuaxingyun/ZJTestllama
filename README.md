# 本地文本风控

这个 UIKit 示例使用 llama.cpp 在 iPhone 本地运行 Qwen3Guard-Gen-0.6B 的 Q4_K_M GGUF。输入经审核后，只有模型返回 `Safety: Safe` 且 `Categories: None` 才放行。`Unsafe`、`Controversial`、模型错误和无法解析的输出均拦截。当前项目没有网络发送功能，因此“放行”只更新界面状态；以后加入发送功能时，应只在 `decision.allowed` 为 `true` 的分支调用。

## 主要代码

- `ZJModelDownloadManager.swift`：前台下载、断点续传、网络与空间检查、文件校验。
- `ZJQwen3GuardReviewer.swift`：构造 Qwen3Guard 审核提示词并解析模型结果。
- `ZJLlamaInferenceRuntime.c/h`：通过 llama.cpp 加载 GGUF 并执行推理。
- `ZJViewController.swift`：首页下载进度和文本审核页面。

## 依赖

- `Vendor/llama.xcframework`：llama.cpp 官方 `b12758` iOS XCFramework，SHA-256（原始 zip）`85c88642de675f13fae54c02924b491e21077262c460ee957806563af3ab4abe`。
- Alamofire 5.12.2 通过 CocoaPods 集成，负责模型的流式网络下载。
- 模型从 [mradermacher 的 GGUF 量化版本](https://huggingface.co/mradermacher/Qwen3Guard-Gen-0.6B-GGUF) 异步下载到 App 的 Application Support 目录。SHA-256 为 `2e73a1411746e6dbd8a71b4d22dc66369044283f433b81ed6e4006cab4af9859`，大小约 484 MB。项目目录不保存 GGUF 文件，也不会将它打进 App。
- 审核提示格式来自 [Qwen 官方模型](https://huggingface.co/Qwen/Qwen3Guard-Gen-0.6B) 的 `tokenizer_config.json` 用户输入模板。

打开 `ZJTestllama.xcworkspace`，选择 iPhone 设备运行。iOS 16.4 及以上进入前台满 5 秒后，系统检测到有网络连接才自动下载模型，无需进入审核页。断网时不发起请求；下载中断网会暂停并保留进度，网络恢复且 App 仍在前台时自动续传。首页和审核页显示已下载大小、总大小和百分比，首页另有进度条。已有有效模型时不下载；没有时，只有设备可用空间达到 10 GB 才下载。下载内容写入沙盒中的 `.gguf.part` 文件；App 离开前台就停止下载，回到前台满 5 秒后通过 HTTP Range 从已保存的字节位置续传。App 被终止后，下次进入前台也会从 `.part` 文件续传。只有文件大小和 SHA-256 均正确，才移动到正式 `.gguf` 路径；审核页只在取得已校验的正式文件后加载模型，下载失败、空间不足或模型加载失败时按钮保持禁用。已下载的模型在 App 更新后保留，卸载 App 时会删除。审核过程在串行后台队列执行，不上传输入文本。iOS 15 至 16.3 的服务端审核接口尚未配置，审核暂不可用。
