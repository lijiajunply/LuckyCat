import Foundation

nonisolated enum AIToolRiskLevel: String, Codable, Equatable, Sendable {
    case readOnly = "L0"
    case runtime = "L1"
    case persistent = "L2"

    var displayTitle: String {
        switch self {
        case .readOnly: "只读观测 (L0)"
        case .runtime: "运行时调控 (L1)"
        case .persistent: "持久配置变更 (L2)"
        }
    }
}

nonisolated enum AIControlSource: String, Codable, Equatable, Sendable {
    case mcp
    case intent
    case inApp

    var displayTitle: String {
        switch self {
        case .mcp: "MCP 外部代理"
        case .intent: "快捷指令 / Siri"
        case .inApp: "内置 AI 助手"
        }
    }
}

nonisolated enum AIJSONValue: Codable, Equatable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([AIJSONValue])
    case object([String: AIJSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([AIJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: AIJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var intValue: Int? {
        switch self {
        case .int(let value): return value
        case .double(let value): return Int(value)
        default: return nil
        }
    }

    var boolValue: Bool? {
        if case .bool(let value) = self { return value }
        return nil
    }

    var stringArrayValue: [String]? {
        guard case .array(let items) = self else { return nil }
        var result: [String] = []
        for item in items {
            guard let text = item.stringValue else { return nil }
            result.append(text)
        }
        return result
    }

    var objectValue: [String: AIJSONValue]? {
        if case .object(let value) = self { return value }
        return nil
    }

    func prettyPrintedJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(self), let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}

nonisolated struct AIToolDescriptor: Codable, Equatable, Sendable {
    let name: String
    let description: String
    let riskLevel: AIToolRiskLevel
    let inputSchema: AIJSONValue
}

nonisolated struct AIControlRequest: Codable, Equatable, Sendable {
    let tool: String
    let arguments: [String: AIJSONValue]
    let source: AIControlSource
    let clientInfo: String?

    init(
        tool: String,
        arguments: [String: AIJSONValue] = [:],
        source: AIControlSource = .mcp,
        clientInfo: String? = nil
    ) {
        self.tool = tool
        self.arguments = arguments
        self.source = source
        self.clientInfo = clientInfo
    }
}

nonisolated struct AIControlResponse: Codable, Equatable, Sendable {
    let ok: Bool
    let data: AIJSONValue?
    let error: String?
    let errorCode: String?
    let snapshotId: String?

    static func success(_ data: AIJSONValue, snapshotId: UUID? = nil) -> Self {
        Self(ok: true, data: data, error: nil, errorCode: nil, snapshotId: snapshotId?.uuidString)
    }

    static func failure(_ error: AIControlError) -> Self {
        Self(ok: false, data: nil, error: error.localizedDescription, errorCode: error.code, snapshotId: nil)
    }
}

nonisolated struct AIControlConfirmationRequest: Equatable, Sendable {
    let tool: String
    let riskLevel: AIToolRiskLevel
    let title: String
    let summary: String
    let diffLines: [String]
    let source: AIControlSource
    let clientInfo: String?
}

nonisolated enum AIControlError: LocalizedError, Equatable, Sendable {
    case disabled(String)
    case unauthorized(String)
    case unknownTool(String)
    case invalidArguments(String)
    case busy(String)
    case denied(String)
    case notConnected(String)
    case notFound(String)
    case executionFailed(String)

    var code: String {
        switch self {
        case .disabled: "disabled"
        case .unauthorized: "unauthorized"
        case .unknownTool: "unknown_tool"
        case .invalidArguments: "invalid_arguments"
        case .busy: "busy"
        case .denied: "denied"
        case .notConnected: "not_connected"
        case .notFound: "not_found"
        case .executionFailed: "execution_failed"
        }
    }

    var errorDescription: String? {
        switch self {
        case .disabled(let message),
             .unauthorized(let message),
             .unknownTool(let message),
             .invalidArguments(let message),
             .busy(let message),
             .denied(let message),
             .notConnected(let message),
             .notFound(let message),
             .executionFailed(let message):
            return message
        }
    }
}
