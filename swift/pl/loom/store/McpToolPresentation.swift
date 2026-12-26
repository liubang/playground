// Copyright (c) 2026 The Authors. All rights reserved.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//      https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

import Foundation

// Pure presentation derivations for the MCP settings tools section:
// server-local name / clean description resolution, JSON Schema →
// parameter rows + pretty JSON text, and listText allowlist editing.
// Kept free of SwiftUI so unit tests cover them directly.

struct McpToolParam: Equatable, Sendable, Identifiable {
    let name: String
    let typeLabel: String
    let required: Bool
    let description: String
    let enumValues: [String]
    let defaultText: String?

    var id: String {
        name
    }
}

/// Server-local name used by auto_review_tools / enabled_tools / disabled_tools.
/// Prefers the backend's local_name (exact wire identifier); falls back to
/// unwrapping mcp__{server}__{tool} for older servers.
func mcpToolLocalName(_ tool: McpServerStatus.McpTool, serverName: String) -> String {
    if let local = tool.localName, !local.isEmpty {
        return local
    }
    let prefix = "mcp__\(serverName)__"
    if tool.name.hasPrefix(prefix) {
        return String(tool.name.dropFirst(prefix.count))
    }
    if tool.name.hasPrefix("mcp__") {
        let rest = tool.name.dropFirst(5)
        if let range = rest.range(of: "__") {
            return String(rest[range.upperBound...])
        }
    }
    return tool.name
}

/// Strips the adapter's `[MCP server "name"] ` attribution prefix; the row
/// already shows which server it belongs to.
func mcpToolCleanDescription(_ tool: McpServerStatus.McpTool, serverName: String) -> String {
    let desc = tool.description ?? ""
    let exact = "[MCP server \"\(serverName)\"] "
    if desc.hasPrefix(exact) {
        return String(desc.dropFirst(exact.count))
    }
    if desc.hasPrefix("[MCP server "), let close = desc.range(of: "\"] ") {
        return String(desc[close.upperBound...])
    }
    return desc
}

/// Collapsed card subtitle: transport + command (with args) or URL.
func mcpSummaryMeta(_ card: McpDraft) -> String {
    var srv: [String: JSONValue] = [:]
    let fields = card.transport == .http ? mcpHTTPFields : mcpStdioFields
    let states = card.transport == .http ? card.http : card.stdio
    collectFields(fields, states, into: &srv)
    if card.transport == .http {
        let url = srv["url"]?.stringValue ?? ""
        return "HTTP · \(url.isEmpty ? "未配置 URL" : url)"
    }
    var parts: [String] = []
    if let command = srv["command"]?.stringValue, !command.isEmpty {
        parts.append(command)
    }
    if case let .array(args)? = srv["args"] {
        parts.append(contentsOf: args.compactMap(\.stringValue))
    }
    let commandLine = parts.joined(separator: " ")
    return "stdio · \(commandLine.isEmpty ? "未配置命令" : commandLine)"
}

/// listText ControlState (.text, one item per line) → trimmed, deduped items.
func mcpListTextItems(_ text: String) -> [String] {
    var seen = Set<String>()
    var out: [String] = []
    for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
        out.append(trimmed)
    }
    return out
}

func togglingMcpAutoReview(_ current: String, tool: String, enabled: Bool) -> String {
    var items = mcpListTextItems(current)
    if enabled {
        if !items.contains(tool) {
            items.append(tool)
        }
    } else {
        items.removeAll { $0 == tool }
    }
    return items.joined(separator: "\n")
}

/// Pretty JSON for the raw JSON Schema view (sorted keys, no `\/` escaping).
func mcpPrettySchema(_ schema: JSONValue?) -> String {
    guard let schema else { return "{}" }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    guard let data = try? encoder.encode(schema),
          let text = String(data: data, encoding: .utf8)
    else { return schema.prettyPrinted }
    return text
}

/// Top-level parameters from a JSON Schema `properties` map, sorted by name
/// (matching the sorted keys in the JSON Schema tab).
func mcpSchemaParams(_ schema: JSONValue?) -> [McpToolParam] {
    guard case let .object(props)? = schema?["properties"] else { return [] }
    let requiredSet: Set<String> = {
        guard case let .array(items)? = schema?["required"] else { return [] }
        return Set(items.compactMap(\.stringValue))
    }()
    return props.keys.sorted().compactMap { key in
        guard let prop = props[key] else { return nil }
        let enumValues: [String] = {
            guard case let .array(values)? = prop["enum"] else { return [] }
            return values.map(jsonScalarText)
        }()
        let defaultText = prop["default"].flatMap { $0 == .null ? nil : jsonScalarText($0) }
        return McpToolParam(
            name: key,
            typeLabel: mcpTypeLabel(prop),
            required: requiredSet.contains(key),
            description: prop["description"]?.stringValue ?? "",
            enumValues: enumValues,
            defaultText: defaultText,
        )
    }
}

/// Short human-readable JSON Schema type label (arrays with element type,
/// unions from type array / anyOf / oneOf, enum, $ref names).
func mcpTypeLabel(_ schema: JSONValue?) -> String {
    guard let schema else { return "any" }
    if let type = schema["type"]?.stringValue {
        if type == "array", let items = schema["items"] {
            return "array<\(mcpTypeLabel(items))>"
        }
        return type
    }
    if case let .array(types)? = schema["type"] {
        let labels = types.compactMap { value -> String? in
            guard let s = value.stringValue else { return nil }
            return s
        }
        if !labels.isEmpty {
            return labels.joined(separator: " | ")
        }
    }
    for (key, separator) in [("anyOf", " | "), ("oneOf", " | "), ("allOf", " & ")] {
        if case let .array(subs)? = schema[key], !subs.isEmpty {
            let labels = subs.map { sub -> String in
                if let ref = sub["$ref"]?.stringValue {
                    return String(ref.split(separator: "/").last ?? Substring(ref))
                }
                return mcpTypeLabel(sub)
            }
            var seen = Set<String>()
            return labels.filter { seen.insert($0).inserted }.joined(separator: separator)
        }
    }
    if schema["enum"] != nil {
        return "enum"
    }
    if schema["properties"] != nil {
        return "object"
    }
    if let ref = schema["$ref"]?.stringValue {
        return String(ref.split(separator: "/").last ?? Substring(ref))
    }
    return "any"
}

private func jsonScalarText(_ value: JSONValue) -> String {
    switch value {
    case let .string(s): return s
    case let .bool(b): return b ? "true" : "false"
    case .null: return "null"
    default:
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(value),
              let s = String(data: data, encoding: .utf8)
        else { return value.prettyPrinted }
        return s
    }
}
