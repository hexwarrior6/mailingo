import Foundation

/// 邮件头展示元数据（供阅读头展示发件人、头像缩写、收件人摘要、抄送与日期）。
///
/// 纯值类型，只依赖 Foundation，放在 `EmailCore` 便于独立单测与跨模块复用。
public struct EmailHeaderMetadata: Equatable, Sendable {
    public var senderName: String
    public var senderAddress: String
    public var rawFrom: String
    public var recipientDisplay: String
    public var rawTo: String
    public var rawCc: String
    public var date: Date?
    public var initials: String
    public var messageID: String?

    public init(
        senderName: String,
        senderAddress: String,
        rawFrom: String,
        recipientDisplay: String,
        rawTo: String,
        rawCc: String,
        date: Date?,
        initials: String,
        messageID: String?
    ) {
        self.senderName = senderName
        self.senderAddress = senderAddress
        self.rawFrom = rawFrom
        self.recipientDisplay = recipientDisplay
        self.rawTo = rawTo
        self.rawCc = rawCc
        self.date = date
        self.initials = initials
        self.messageID = messageID
    }

    /// 从已解码的邮件头字段构建展示元数据。
    public static func parse(
        rawFrom: String,
        rawTo: String,
        rawCc: String,
        date: Date?,
        messageID: String? = nil
    ) -> EmailHeaderMetadata {
        let (senderName, senderAddress) = splitMailbox(rawFrom)
        let recipientDisplay = formatRecipientSummary(rawTo)
        return EmailHeaderMetadata(
            senderName: senderName,
            senderAddress: senderAddress,
            rawFrom: rawFrom.trimmingCharacters(in: .whitespacesAndNewlines),
            recipientDisplay: recipientDisplay,
            rawTo: rawTo.trimmingCharacters(in: .whitespacesAndNewlines),
            rawCc: rawCc.trimmingCharacters(in: .whitespacesAndNewlines),
            date: date,
            initials: makeInitials(from: senderName.isEmpty ? senderAddress : senderName),
            messageID: messageID
        )
    }

    public static func splitMailbox(_ raw: String) -> (name: String, address: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let open = trimmed.firstIndex(of: "<"),
              let close = trimmed[open...].firstIndex(of: ">") else {
            return (trimmed, trimmed.contains("@") ? trimmed : "")
        }
        var name = trimmed[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
        if name.count >= 2, name.hasPrefix("\""), name.hasSuffix("\"") {
            name = String(name.dropFirst().dropLast())
        }
        let address = String(trimmed[trimmed.index(after: open)..<close])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (name.isEmpty ? address : name, address)
    }

    public static func formatRecipientSummary(_ rawTo: String) -> String {
        let trimmed = rawTo.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let parts = trimmed.split(separator: ",").map { splitMailbox(String($0)).name }.filter { !$0.isEmpty }
        return parts.joined(separator: "、")
    }

    public static func makeInitials(from display: String) -> String {
        let cleaned = display
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        guard let firstScalar = cleaned.unicodeScalars.first else { return "?" }
        // CJK 姓名直接取首字
        if (0x4E00...0x9FFF).contains(firstScalar.value) || (0x3400...0x4DBF).contains(firstScalar.value) {
            return String(firstScalar)
        }
        let words = cleaned
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard let first = words.first?.first else { return String(firstScalar).uppercased() }
        if words.count >= 2, let last = words.last?.first {
            return "\(first)\(last)".uppercased()
        }
        return String(first).uppercased()
    }
}
