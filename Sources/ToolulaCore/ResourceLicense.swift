import Foundation

/// A review aid for one repository revision. No decision here grants a right to distribute.
public struct ResourceLicense: Codable, Equatable, Sendable {
    public enum Category: String, Codable, Sendable {
        case permissive, reciprocal, remotion, custom, multiple, missing
    }
    public let category: Category
    public let identifier: String?
    public let paths: [String]
    public let text: String
    public let notice: Bool

    public var title: String {
        switch category {
        case .missing: return String(localized: "未找到许可证")
        case .multiple: return String(localized: "多份许可文件")
        case .remotion: return "Remotion License"
        case .custom: return identifier ?? String(localized: "自定义或未识别条款")
        default: return identifier ?? "—"
        }
    }

    public var guidance: String {
        switch category {
        case .missing:
            return String(localized: "未确认使用授权。请先联系作者，再修改、商用或分发。")
        case .multiple:
            return String(localized: "仓库包含多份许可文件，请核对各组件适用的条款和可选授权。")
        case .custom:
            return String(localized: "无法自动确认商业和再分发权利，请阅读原文并核对所需授权。")
        case .remotion:
            return String(localized: "个人和符合条件的小团队可免费创作视频。营利组织达到 4 人通常需商业许可。请核对团队人数、产品集成和衍生销售限制。")
        case .reciprocal:
            return String(localized: "分发或提供网络服务时可能涉及源码提供和相同许可义务。请按版本和集成方式核对。")
        case .permissive:
            if identifier == "Apache-2.0" {
                return String(localized: "通常允许商用。分发时附许可，标记修改，保留适用的署名和 NOTICE。")
            }
            return String(localized: "通常允许商用。分发时保留版权、许可及免责声明，并核对署名条件。")
        }
    }

    static func assess(repo: String, files: [String], spdx: String?, text: String) -> Self {
        let paths = files.filter { file in
            let stem = file.lowercased().split(whereSeparator: { ".-_ ".contains($0) }).first
            return ["license", "licenses", "licence", "licences", "copying", "copyright", "unlicense"].contains(stem)
        }.sorted()
        let notice = files.contains { $0.uppercased().split(separator: ".").first == "NOTICE" }
        let code = spdx.flatMap { ["NOASSERTION", "NONE", ""].contains($0) ? nil : $0 }
        let category: Category
        if paths.isEmpty {
            category = .missing
        } else if paths.count > 1 {
            category = .multiple
        } else if repo.lowercased() == "remotion-dev/remotion",
                  text.contains("Remotion License"), text.contains("Free License"),
                  text.contains("Company License"), text.contains("3 employees") {
            category = .remotion
        } else if let code, !text.isEmpty {
            switch code {
            case "MIT", "Apache-2.0", "ISC", "BSD-2-Clause", "BSD-3-Clause": category = .permissive
            case "GPL-2.0", "GPL-3.0", "AGPL-3.0", "LGPL-2.1", "LGPL-3.0", "MPL-2.0",
                 "GPL-2.0-only", "GPL-3.0-only", "GPL-3.0-or-later", "AGPL-3.0-only": category = .reciprocal
            default: category = .custom
            }
        } else {
            category = .custom
        }
        return Self(category: category, identifier: code, paths: paths, text: text, notice: notice)
    }
}
