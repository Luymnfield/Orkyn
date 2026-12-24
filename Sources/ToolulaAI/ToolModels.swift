import AppKit
import SwiftUI

// 工具页用哪个对话模型 (优化提示词、写词、认照片): 每个工具单独记住, 本机和已连接的云端模型都能选

@MainActor
final class ToolModels: ObservableObject {
    static let shared = ToolModels()
    enum Tool: String { case image, video, music }

    @Published private var picks = UserDefaults.standard.dictionary(forKey: "toolModels") as? [String: String] ?? [:] {
        didSet { UserDefaults.standard.set(picks, forKey: "toolModels") }
    }

    /// The tool's own pick, or the default chat model while that pick is unavailable.
    func id(_ tool: Tool) -> String {
        if let pick = picks[tool.rawValue], ModelManager.shared.model(pick) != nil { return pick }
        return ModelManager.shared.chatModel
    }

    func set(_ id: String, for tool: Tool) { picks[tool.rawValue] = id }
}

/// 用对话模型改写一段文字
enum PromptAssist {
    @MainActor
    static func run(_ tool: ToolModels.Tool, system: String, text: String) async throws -> String {
        let messages: [[String: Any]] = [["role": "system", "content": system], ["role": "user", "content": text]]
        let result = try await LLMClient.stream(model: ToolModels.shared.id(tool), messages: messages, tools: nil, reasoning: "none") { _, _ in }
        let out = result.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !out.isEmpty else { throw Failure.empty }
        return out
    }

    enum Failure: LocalizedError {
        case empty
        var errorDescription: String? { String(localized: "模型没有返回内容，请换一个模型再试。") }
    }
}

/// Current model as a button. It opens the same picker as Chat.
struct ToolModelButton: View {
    @ObservedObject private var models = ModelManager.shared
    let selection: String
    var visionOnly = false
    let pick: (String) -> Void
    @State private var picking = false

    var body: some View {
        let model = models.model(selection)
        Button { picking = true } label: {
            HStack(spacing: 6) {
                if let model, model.isCloud { ProviderMark(name: model.providerName, size: 14) }
                else { Image(systemName: "desktopcomputer").font(.system(size: 11)).foregroundStyle(PelorusTheme.subtle) }
                Text(verbatim: name(model)).lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(PelorusTheme.subtle)
            }
            .font(.callout.weight(.medium))
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(PelorusTheme.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .help(Text("换一个模型：本机的，或已连接的云端模型"))
        .accessibilityLabel(Text("模型")).accessibilityValue(Text(verbatim: name(model)))
        .popover(isPresented: $picking, arrowEdge: .bottom) {
            ModelPickerPanel(selection: selection, reasoning: .constant("none"), effort: .constant(nil), tool: true, visionOnly: visionOnly) { id in
                pick(id)
                picking = false
            } manage: {
                picking = false
                AppDelegate.current?.app?.openSettings(.cloud)
            }
        }
    }

    private func name(_ model: LMModel?) -> String {
        guard let model else { return selection.split(separator: "/").last.map(String.init) ?? selection }
        return model.isCloud ? model.remoteName : model.displayName
    }
}

/// Model choice and the action that uses it, under a prompt box.
struct AssistRow: View {
    @ObservedObject private var tools = ToolModels.shared
    let tool: ToolModels.Tool
    let busy: Bool
    let disabled: Bool
    let help: LocalizedStringKey
    let action: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            ToolModelButton(selection: tools.id(tool)) { tools.set($0, for: tool) }
            Spacer(minLength: 4)
            Button(action: action) {
                HStack(spacing: 5) {
                    if busy { ProgressView().controlSize(.mini) } else { Image(systemName: "wand.and.stars") }
                    Text("AI 优化")
                }.fixedSize()
            }
            .buttonStyle(.studioSoft).disabled(disabled || busy).help(Text(help))
        }
    }
}

/// 修图页: 认照片、修照片用的模型 (要能看图)
struct PhotoModelRow: View {
    @ObservedObject private var models = ModelManager.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("修图模型").font(.callout).foregroundStyle(PelorusTheme.subtle).fixedSize()
                Spacer(minLength: 4)
                ToolModelButton(selection: models.photoModel, visionOnly: true) { models.photoModel = $0 }
            }
            if let model = models.model(models.photoModel), model.isCloud {
                Text("照片会缩小后发送给 \(model.providerName) 识别。").font(.caption).foregroundStyle(PelorusTheme.subtle)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: - 云端图片模型 (OpenAI 兼容的 images/generations 接口)

enum CloudImages {
    /// Providers without this endpoint are left out, even if they list image models.
    static func supports(_ provider: Provider) -> Bool {
        guard provider.kind == "openai", let host = URL(string: provider.baseURL)?.host else { return false }
        return !["openrouter.ai", "api.groq.com", "api.deepseek.com", "api.mistral.ai"].contains(host)
    }

    static func isImageModel(_ id: String) -> Bool {
        let s = id.lowercased()
        guard !["edit", "embed", "vision", "caption"].contains(where: s.contains) else { return false }
        return ["gpt-image", "chatgpt-image", "dall-e", "imagen", "flux", "seedream", "cogview", "glm-image", "qwen-image", "z-image",
                "stable-diffusion", "sdxl", "kolors", "hidream", "recraft", "ideogram", "-image"].contains(where: s.contains)
    }

    @MainActor
    static var models: [LMModel] { models(ModelManager.shared.providers) }

    static func models(_ providers: [Provider]) -> [LMModel] {
        providers.filter(supports).flatMap { p in
            p.models.filter(isImageModel).map {
                LMModel(id: "cloud:\(p.id.uuidString)/\($0)", type: "image", loaded: false, context: 0, toolUse: false, providerName: p.name, remoteName: $0)
            }
        }
    }

    static func size(_ model: String, _ aspect: ImageAspect, _ quality: ImageQuality) -> (Int, Int) {
        let m = model.lowercased()
        let long = m.contains("dall-e-3") ? 1792 : 1536
        if m.contains("dall-e-2") { return (1024, 1024) }
        if m.contains("gpt-image") || m.contains("dall-e") {
            return aspect.ratio == 1 ? (1024, 1024) : aspect.ratio > 1 ? (long, 1024) : (1024, long)
        }
        let (w, h) = quality.size(aspect)
        return ((w + 32) / 64 * 64, (h + 32) / 64 * 64)
    }

    /// One picture per request: several services accept only one.
    static func body(model: String, host: String, prompt: String, aspect: ImageAspect, quality: ImageQuality) -> [String: Any] {
        let (w, h) = size(model, aspect, quality), m = model.lowercased()
        var body: [String: Any] = ["model": model, "prompt": prompt]
        switch host {
        case "api.siliconflow.cn", "api.siliconflow.com": body["image_size"] = "\(w)x\(h)"
        case "api.together.ai", "api.together.xyz": body["width"] = w; body["height"] = h
        default: body["size"] = "\(w)x\(h)"
        }
        if m.contains("gpt-image") { body["quality"] = quality == .high ? "high" : "medium" }
        if m.contains("dall-e") || m.contains("imagen") || host == "generativelanguage.googleapis.com" { body["response_format"] = "b64_json" }
        if m.contains("dall-e-3") { body["quality"] = quality == .high ? "hd" : "standard" }
        return body
    }

    enum Picture: Equatable { case data(Data), url(URL) }

    static func picture(_ data: Data) -> Picture? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let row = ((json["data"] ?? json["images"]) as? [[String: Any]])?.first else { return nil }
        if let b64 = row["b64_json"] as? String, let bytes = Data(base64Encoded: b64) { return .data(bytes) }
        if let link = row["url"] as? String, let url = URL(string: link), url.scheme == "https" { return .url(url) }
        return nil
    }

    struct Failure: LocalizedError {
        let text: String
        var errorDescription: String? { text }
    }

    /// 画一张, 返回图片数据
    static func generate(_ endpoint: Endpoint, prompt: String, aspect: ImageAspect, quality: ImageQuality) async throws -> Data {
        var req = URLRequest(url: endpoint.base.appendingPathComponent("images/generations"))
        req.httpMethod = "POST"
        req.timeoutInterval = 300
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        LLMClient.authorize(&req, key: endpoint.key, kind: endpoint.kind)
        req.httpBody = try JSONSerialization.data(withJSONObject: body(model: endpoint.model, host: endpoint.base.host ?? "", prompt: prompt,
                                                                      aspect: aspect, quality: quality))
        let (data, response) = try await URLSession.shared.data(for: req)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200, let picture = picture(data) else {
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let detail = (json?["error"] as? [String: Any])?["message"] as? String ?? json?["message"] as? String ?? "HTTP \(code)"
            throw Failure(text: String(detail.prefix(300)))
        }
        switch picture {
        case .data(let bytes): return bytes
        case .url(let url): return try await URLSession.shared.data(from: url).0
        }
    }
}

extension ImageModels {
    /// The connected cloud model picked for the Image page, if any.
    var cloud: LMModel? { selectedId.hasPrefix("cloud:") ? CloudImages.models.first { $0.id == selectedId } : nil }
    var choice: (id: String, name: String) { cloud.map { ($0.id, $0.remoteName) } ?? (selected.id, selected.name) }
    var choiceReady: Bool { cloud != nil || isReady(selected) }
}

/// 绘图页: 已连接的云端图片模型
struct CloudImagePicker: View {
    @ObservedObject private var manager = ModelManager.shared
    @ObservedObject private var images = ImageModels.shared

    var body: some View {
        let list = CloudImages.models
        VStack(alignment: .leading, spacing: 6) {
            Text("云端图片模型").font(.callout.weight(.semibold))
            if list.isEmpty {
                Text("连接 OpenAI、SiliconFlow 等有图片模型的服务商并获取模型列表后，可以在这里选用。")
                    .font(.caption).foregroundStyle(PelorusTheme.subtle).fixedSize(horizontal: false, vertical: true)
                Button("管理云端 API") { AppDelegate.current?.app?.openSettings(.cloud) }.buttonStyle(.studioSoft).controlSize(.small)
            }
            ForEach(list) { model in
                let on = images.selectedId == model.id
                Button { images.selectedId = model.id } label: {
                    HStack(spacing: 8) {
                        ProviderMark(name: model.providerName, size: 16)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: model.remoteName).font(.callout.weight(.medium)).lineLimit(1)
                            Text(verbatim: model.providerName).font(.caption).foregroundStyle(PelorusTheme.subtle)
                        }
                        Spacer(minLength: 4)
                        if on { Image(systemName: "checkmark").font(.caption.weight(.semibold)).foregroundStyle(PelorusTheme.accentText) }
                    }
                    .padding(9)
                    .background(on ? PelorusTheme.navSelected : PelorusTheme.ink.opacity(0.03), in: RoundedRectangle(cornerRadius: 10))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
            }
            if !list.isEmpty {
                Text("提示词会发送给服务商，并按服务商的价格计费。").font(.caption).foregroundStyle(PelorusTheme.subtle)
            }
        }
    }
}
