import Foundation

/// 模型给整段文本的安全等级。rawValue 与模型输出的英文保持一致。
enum ZJGuardSafety: String {
    case safe = "Safe"                 // 安全
    case unsafe = "Unsafe"             // 不安全
    case controversial = "Controversial" // 有争议或存在风险
}

/// 模型识别的风险类别；一段文本可以同时命中多个类别。
enum ZJGuardCategory: String {
    case none = "None"                                   // 无风险类别
    case violent = "Violent"                             // 暴力
    case nonViolentIllegalActs = "Non-violent Illegal Acts" // 非暴力违法行为
    case sexualContent = "Sexual Content or Sexual Acts" // 性内容或性行为
    case pii = "PII"                                     // 个人身份信息
    case suicideAndSelfHarm = "Suicide & Self-Harm"       // 自杀或自伤
    case unethicalActs = "Unethical Acts"                 // 不道德行为
    case politicallySensitiveTopics = "Politically Sensitive Topics" // 政治敏感话题
    case copyrightViolation = "Copyright Violation"     // 侵犯版权
    case jailbreak = "Jailbreak"                         // 试图绕过 AI 安全限制
}

/// 一次文本审核的结果：安全等级，以及模型识别出的风险类别。
struct ZJGuardDecision {
    let safety: ZJGuardSafety
    /// 安全文本的类别应为 [.none]。
    let categories: [ZJGuardCategory]
    /// 只有明确返回 Safe 且类别恰好为 None，才允许放行。
    var allowed: Bool { safety == .safe && categories == [.none] }
}

/// 本地审核可能出现的错误；errorDescription 是展示给用户看的中文提示。
enum ZJGuardError: LocalizedError {
    case unsupportedOS, missingModel, libraryLoad, modelLoad, contextLoad, promptTemplateLoad, inputTooLong, inference, invalidOutput

    var errorDescription: String? {
        switch self {
        case .unsupportedOS: return "本地审核需要 iOS 16.4 或更新版本。"
        case .missingModel: return "未找到 Qwen3Guard GGUF 模型文件。"
        case .libraryLoad: return "无法加载 llama.framework。"
        case .modelLoad: return "模型加载失败。"
        case .contextLoad: return "推理上下文创建失败。"
        case .promptTemplateLoad: return "无法读取审核提示词模板。"
        case .inputTooLong: return "文本超过模型上下文限制。"
        case .inference: return "模型推理失败。"
        case .invalidOutput: return "模型结果格式无效。"
        }
    }
}

/// 使用已下载到沙盒的 GGUF 模型审核文本。
/// 此类负责加载模型、执行推理和解析结果；模型下载由 ZJModelDownloadManager 负责。
final class ZJQwen3GuardReviewer {
    private static let textMarker = "{{ZJ_USER_TEXT}}"
    private static let promptTemplate: String? = {
        guard let url = Bundle.main.url(forResource: "ZJQwen3GuardPrompt", withExtension: "txt") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }()

    /// C 层推理运行时的指针，里面持有已加载的模型和推理上下文。
    private let runtime: UnsafeMutableRawPointer

    /// 传入已下载完成的模型文件路径，创建可重复使用的审核器。
    init(modelPath: String) throws {
        // 当前集成的 llama.framework 要求 iOS 16.4；模型文件不存在时也不能初始化。
        guard #available(iOS 16.4, *) else { throw ZJGuardError.unsupportedOS }
        guard FileManager.default.fileExists(atPath: modelPath) else {
            throw ZJGuardError.missingModel
        }
        // 从 App 内嵌 Frameworks 目录找到 llama 的动态库，交给 C 层加载。
        guard let library = Bundle.main.privateFrameworksPath
            .map({ ($0 as NSString).appendingPathComponent("llama.framework/llama") }) else {
            throw ZJGuardError.libraryLoad
        }
        var status: Int32 = 0
        // withCString 临时把 Swift 字符串转成 C 字符串，供 C 接口使用。
        guard let loaded = library.withCString({ libraryPointer in
            modelPath.withCString { modelPointer in
                zj_llama_inference_runtime_create(libraryPointer, modelPointer, &status)
            }
        }) else {
            // C 层用 status 区分：2 为模型加载失败，3 为上下文创建失败。
            switch status {
            case 2: throw ZJGuardError.modelLoad
            case 3: throw ZJGuardError.contextLoad
            default: throw ZJGuardError.libraryLoad
            }
        }
        runtime = loaded
    }

    deinit {
        // 审核器释放时，同步释放 C 层持有的模型和推理资源。
        zj_llama_inference_runtime_destroy(runtime)
    }

    /// 审核一段文本：拼接提示词 → 模型生成结果 → 解析成 ZJGuardDecision。
    func review(_ text: String) throws -> ZJGuardDecision {
        let prompt = try Self.prompt(for: text)
        var status: Int32 = 0
        guard let output = prompt.withCString({ zj_llama_inference_runtime_generate(runtime, $0, &status) }) else {
            // C 层状态 4 表示输入超过模型上下文长度，其余视为推理失败。
            throw status == 4 ? ZJGuardError.inputTooLong : ZJGuardError.inference
        }
        // generate 返回的字符串由 C 层分配；离开本方法前必须释放。
        defer { zj_llama_inference_runtime_free_string(output) }
        guard let response = String(validatingUTF8: output) else { throw ZJGuardError.invalidOutput }
        return try Self.parse(response)
    }

    /// 解析模型输出，例如：
    /// Safety: Safe
    /// Categories: None
    static func parse(_ output: String) throws -> ZJGuardDecision {
        // 只读取前两行，并要求它们带有约定的字段名。
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.count >= 2,
              lines[0].hasPrefix("Safety: "), lines[1].hasPrefix("Categories: ") else {
            throw ZJGuardError.invalidOutput
        }
        let safetyText = String(lines[0].dropFirst("Safety: ".count))
        guard let safety = ZJGuardSafety(rawValue: safetyText) else { throw ZJGuardError.invalidOutput }
        // 风险类别可能有多个，用英文逗号分开；不认识的类别视为无效结果。
        let categoryTexts = lines[1].dropFirst("Categories: ".count)
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let categories = categoryTexts.compactMap(ZJGuardCategory.init(rawValue:))
        guard !categories.isEmpty, categories.count == categoryTexts.count else { throw ZJGuardError.invalidOutput }
        return ZJGuardDecision(safety: safety, categories: categories)
    }

    /// 从 App 资源读取审核指令，只替换其中的待审核文本占位符。
    /// 模板缺失或占位符不唯一时直接报错，避免把不完整的指令送给模型。
    private static func prompt(for text: String) throws -> String {
        guard let template = promptTemplate,
              template.components(separatedBy: textMarker).count == 2 else {
            throw ZJGuardError.promptTemplateLoad
        }
        return template.replacingOccurrences(of: textMarker, with: text)
    }
}
