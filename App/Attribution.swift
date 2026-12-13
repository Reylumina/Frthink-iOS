import Foundation

/// 应用版本与原版归档兼容致谢信息。
///
/// 版本号优先从 `Bundle.main.infoDictionary` 动态读取（`CFBundleShortVersionString` / `CFBundleVersion`），
/// 避免工程版本升级后关于页硬编码滞后。
enum Attribution {
    /// 当前应用展示名（跟随 Info.plist 的 `CFBundleDisplayName`，回落 `Trama`）。
    static var displayName: String {
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? ""
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Trama" : trimmed
    }

    /// 营销版本号（如 `0.5.2`）。
    static var shortVersion: String {
        let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "0.5.2" : trimmed
    }

    /// 构建号（如 `1`）。
    static var buildNumber: String {
        let raw = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "1" : trimmed
    }

    /// 设置首页与关于页共用的版本行（如 `Trama v0.5.2 (1)`）。
    static var versionLine: String {
        "\(displayName) v\(shortVersion) (\(buildNumber))"
    }

    /// 简短版本文本（如 `v0.5.2`）。
    static var compactVersion: String {
        "v\(shortVersion)"
    }

    /// 产品定位简介。
    static let productSummary =
        "面向中文长篇创作的原生 iOS 写作工作台，内置本地加密存储、事件溯源世界账本、BM25F 历史预检与多协议模型直连。"

    /// 兼容归档基线与原作者致谢。
    static let originalAppName = "Frthink"
    static let originalVersion = "v0.8.236"
    static let originalAuthor = "Fr33"
    static let creditLine = "归档导入与提示词基线兼容 Frthink \(originalVersion)（原作者 \(originalAuthor)）"

    static let portNotice = """
    本应用独立迭代长篇叙事引擎与 iOS 原生交互，导出纯明文 JSON 存档，并支持导入 Android 版 Frthink（原作者 Fr33）备份文件。
    原版 Frthink 及其内置提示词模板版权归原作者所有。
    """
}
