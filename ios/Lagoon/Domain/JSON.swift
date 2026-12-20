import Foundation

/// Preserve integer IDs on JSON-RPC peers. A Bool, integer and string with the
/// same printed value are distinct wire types and cannot authorize each other.
enum JSON: Codable, Sendable, Hashable, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral,
           ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral {
    case object([String: JSON]), array([JSON]), string(String), int(Int64), double(Double), bool(Bool), null

    init(arrayLiteral elements: JSON...) { self = .array(elements) }
    init(dictionaryLiteral elements: (String, JSON)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
    init(stringLiteral value: String) { self = .string(value) }
    init(integerLiteral value: Int64) { self = .int(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }

    init(data: Data) throws { self = try JSONDecoder().decode(Self.self, from: data) }
    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    init(from decoder: Decoder) throws {
        guard decoder.codingPath.count < 96 else { throw ClientFailure.invalidResponse }
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let s = try? value.decode(String.self) { self = .string(s) }
        else if let b = try? value.decode(Bool.self) { self = .bool(b) }
        else if let i = try? value.decode(Int64.self) { self = .int(i) }
        else if let n = try? value.decode(Double.self) { self = .double(n) }
        else if let a = try? value.decode([JSON].self) { self = .array(a) }
        else { self = .object(try value.decode([String: JSON].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }

    var string: String? { if case .string(let v) = self { v } else { nil } }
    var bool: Bool? { if case .bool(let v) = self { v } else { nil } }
    var int: Int64? { if case .int(let v) = self { v } else { nil } }
    var object: [String: JSON]? { if case .object(let v) = self { v } else { nil } }
    var array: [JSON]? { if case .array(let v) = self { v } else { nil } }
    var text: String { string ?? "" }
    var values: [JSON] { array ?? [] }
    subscript(_ key: String) -> JSON { object?[key] ?? .null }
    subscript(_ index: Int) -> JSON {
        guard let array, array.indices.contains(index) else { return .null }
        return array[index]
    }
}
