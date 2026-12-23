import Foundation

public enum DetectedEncoding: String, Codable, CaseIterable, Sendable, Identifiable {
    case utf8 = "UTF-8"
    case utf8BOM = "UTF-8 BOM"
    case ascii = "ASCII"
    case gb18030 = "GBK/GB18030"
    case utf16LE = "UTF-16 LE"
    case utf16BE = "UTF-16 BE"

    public var id: String { rawValue }

    public var displayName: String { rawValue }

    public var stringEncoding: String.Encoding {
        switch self {
        case .utf8, .utf8BOM:
            return .utf8
        case .ascii:
            return .ascii
        case .gb18030:
            let cfEncoding = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEncoding))
        case .utf16LE:
            return .utf16LittleEndian
        case .utf16BE:
            return .utf16BigEndian
        }
    }

    public var bomLength: Int {
        switch self {
        case .utf8BOM:
            return 3
        case .utf16LE, .utf16BE:
            return 2
        default:
            return 0
        }
    }
}

public enum CSVDelimiter: UInt8, Codable, CaseIterable, Sendable, Identifiable {
    case comma = 0x2C
    case tab = 0x09
    case semicolon = 0x3B

    public var id: UInt8 { rawValue }

    public var displayName: String {
        switch self {
        case .comma: return "逗号 (,)"
        case .tab: return "制表符 (Tab)"
        case .semicolon: return "分号 (;)"
        }
    }

    public var shortName: String {
        switch self {
        case .comma: return ","
        case .tab: return "⇥"
        case .semicolon: return ";"
        }
    }

    public var character: Character {
        switch self {
        case .comma: return ","
        case .tab: return "\t"
        case .semicolon: return ";"
        }
    }
}

public enum LineEnding: String, Codable, Sendable {
    case lf = "LF (\\n)"
    case crlf = "CRLF (\\r\\n)"
    case cr = "CR (\\r)"
    case mixed = "Mixed"

    public var rawTerminator: String {
        switch self {
        case .crlf: return "\r\n"
        case .cr: return "\r"
        case .lf, .mixed: return "\n"
        }
    }
}

public enum ColumnDataType: String, Codable, Sendable {
    case text
    case number
    case date
    case boolean

    public var displayName: String {
        switch self {
        case .text: return "文本"
        case .number: return "数值"
        case .date: return "日期"
        case .boolean: return "布尔"
        }
    }
}

public struct CSVDocumentDescriptor: Codable, Sendable, Identifiable, Equatable {
    public let id: String
    public let displayName: String
    public let fileSize: UInt64
    public var encoding: DetectedEncoding
    public var delimiter: CSVDelimiter
    public var hasHeader: Bool
    public let lineEnding: LineEnding
    public var headers: [String]
    public var columnCount: Int
    public var totalDataRows: UInt64
    public var isIndexComplete: Bool
    public var indexFormatVersion: Int

    public init(
        id: String,
        displayName: String,
        fileSize: UInt64,
        encoding: DetectedEncoding,
        delimiter: CSVDelimiter,
        hasHeader: Bool,
        lineEnding: LineEnding,
        headers: [String],
        columnCount: Int,
        totalDataRows: UInt64,
        isIndexComplete: Bool,
        indexFormatVersion: Int = 1
    ) {
        self.id = id
        self.displayName = displayName
        self.fileSize = fileSize
        self.encoding = encoding
        self.delimiter = delimiter
        self.hasHeader = hasHeader
        self.lineEnding = lineEnding
        self.headers = headers
        self.columnCount = columnCount
        self.totalDataRows = totalDataRows
        self.isIndexComplete = isIndexComplete
        self.indexFormatVersion = indexFormatVersion
    }
}

public struct SearchQuery: Equatable, Sendable {
    public enum Mode: String, Codable, Sendable, CaseIterable, Identifiable {
        case literal = "文本"
        case regex = "正则"

        public var id: String { rawValue }
    }

    public var text: String
    public var mode: Mode
    public var caseSensitive: Bool
    public var columnIndex: Int?

    public init(
        text: String,
        mode: Mode = .literal,
        caseSensitive: Bool = false,
        columnIndex: Int? = nil
    ) {
        self.text = text
        self.mode = mode
        self.caseSensitive = caseSensitive
        self.columnIndex = columnIndex
    }
}

public struct SearchHit: Equatable, Sendable {
    public let rawRowIndex: UInt32
    public let columnIndex: UInt16 // 0xFFFF means full-row / unknown column

    public static let anyColumn: UInt16 = 0xFFFF

    public init(rawRowIndex: UInt32, columnIndex: UInt16) {
        self.rawRowIndex = rawRowIndex
        self.columnIndex = columnIndex
    }
}

public struct SortSpec: Codable, Equatable, Sendable {
    public let columnIndex: Int
    public let ascending: Bool
    public let inferredType: ColumnDataType

    public init(columnIndex: Int, ascending: Bool, inferredType: ColumnDataType) {
        self.columnIndex = columnIndex
        self.ascending = ascending
        self.inferredType = inferredType
    }
}

public struct FilterCondition: Identifiable, Codable, Equatable, Sendable {
    public enum Operator: String, Codable, CaseIterable, Sendable, Identifiable {
        case contains = "包含"
        case notContains = "不含"
        case equals = "等于"
        case notEquals = "不等于"
        case greaterThan = "大于"
        case lessThan = "小于"
        case isEmpty = "为空"
        case isNotEmpty = "非空"
        case regex = "正则匹配"

        public var id: String { rawValue }

        public var requiresValue: Bool {
            switch self {
            case .isEmpty, .isNotEmpty: return false
            default: return true
            }
        }
    }

    public var id: UUID
    public var columnIndex: Int
    public var op: Operator
    public var value: String
    public var caseSensitive: Bool

    public init(
        id: UUID = UUID(),
        columnIndex: Int,
        op: Operator,
        value: String = "",
        caseSensitive: Bool = false
    ) {
        self.id = id
        self.columnIndex = columnIndex
        self.op = op
        self.value = value
        self.caseSensitive = caseSensitive
    }
}

public struct NumericSummary: Codable, Equatable, Sendable {
    public let min: Double
    public let max: Double
    public let sum: Double
    public let mean: Double
    public let stdDev: Double
    public let p50: Double
    public let p95: Double
    public let p99: Double

    public init(
        min: Double,
        max: Double,
        sum: Double,
        mean: Double,
        stdDev: Double,
        p50: Double,
        p95: Double,
        p99: Double
    ) {
        self.min = min
        self.max = max
        self.sum = sum
        self.mean = mean
        self.stdDev = stdDev
        self.p50 = p50
        self.p95 = p95
        self.p99 = p99
    }
}

public struct ValueFrequency: Codable, Equatable, Sendable, Identifiable {
    public var id: String { value }
    public let value: String
    public let count: UInt64

    public init(value: String, count: UInt64) {
        self.value = value
        self.count = count
    }
}

public struct ColumnStats: Codable, Equatable, Sendable {
    public let columnIndex: Int
    public let columnName: String
    public let inferredType: ColumnDataType
    public let totalCount: UInt64
    public let nonEmptyCount: UInt64
    public let emptyCount: UInt64
    public let distinctCount: UInt64
    public let isDistinctApproximate: Bool
    public let minValue: String?
    public let maxValue: String?
    public let numericSummary: NumericSummary?
    public let topValues: [ValueFrequency]
    public let isTopValuesApproximate: Bool

    public init(
        columnIndex: Int,
        columnName: String,
        inferredType: ColumnDataType,
        totalCount: UInt64,
        nonEmptyCount: UInt64,
        emptyCount: UInt64,
        distinctCount: UInt64,
        isDistinctApproximate: Bool,
        minValue: String?,
        maxValue: String?,
        numericSummary: NumericSummary?,
        topValues: [ValueFrequency],
        isTopValuesApproximate: Bool
    ) {
        self.columnIndex = columnIndex
        self.columnName = columnName
        self.inferredType = inferredType
        self.totalCount = totalCount
        self.nonEmptyCount = nonEmptyCount
        self.emptyCount = emptyCount
        self.distinctCount = distinctCount
        self.isDistinctApproximate = isDistinctApproximate
        self.minValue = minValue
        self.maxValue = maxValue
        self.numericSummary = numericSummary
        self.topValues = topValues
        self.isTopValuesApproximate = isTopValuesApproximate
    }
}

public struct CellEditKey: Hashable, Codable, Sendable {
    public let rawRowIndex: UInt64
    public let columnIndex: Int

    public init(rawRowIndex: UInt64, columnIndex: Int) {
        self.rawRowIndex = rawRowIndex
        self.columnIndex = columnIndex
    }
}

public enum EditOperation: Codable, Equatable, Sendable {
    case updateCell(row: UInt64, col: Int, oldValue: String?, newValue: String)
    case deleteRow(row: UInt64)
    case restoreRow(row: UInt64)
    case appendRow(tempID: UInt64, values: [String])
}

public struct ByteRange: Equatable, Sendable {
    public let start: UInt64
    public let end: UInt64 // exclusive

    public var length: Int { Int(clamping: end > start ? end - start : 0) }

    public init(start: UInt64, end: UInt64) {
        self.start = start
        self.end = end
    }
}

public enum CSVScopeError: LocalizedError, Sendable {
    case cannotOpenFile(String)
    case readFailed(Int32)
    case writeFailed(String)
    case invalidRegex(String)
    case indexCorrupted(String)
    case cancelled
    case rowOutOfRange(UInt64)

    public var errorDescription: String? {
        switch self {
        case .cannotOpenFile(let path):
            return "无法打开文件：\(path)"
        case .readFailed(let code):
            return "读取文件失败 (errno: \(code))"
        case .writeFailed(let msg):
            return "写入失败：\(msg)"
        case .invalidRegex(let msg):
            return "正则表达式无效：\(msg)"
        case .indexCorrupted(let msg):
            return "索引文件损坏：\(msg)"
        case .cancelled:
            return "操作已取消"
        case .rowOutOfRange(let row):
            return "行号超出范围：\(row)"
        }
    }
}
