import XCTest
@testable import CSVScopeCore

final class CSVScopeCoreTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("csvscope-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testEncodingDetectionUTF8AndGBK() throws {
        let utf8 = "姓名,城市,金额\n张三,香港,100.5\n".data(using: .utf8)!
        XCTAssertEqual(EncodingDetector.detect(sample: utf8), .utf8)

        let bom = Data([0xEF, 0xBB, 0xBF]) + utf8
        XCTAssertEqual(EncodingDetector.detect(sample: bom), .utf8BOM)

        let ascii = "id,name,amount\n1,alice,42\n".data(using: .ascii)!
        XCTAssertEqual(EncodingDetector.detect(sample: ascii), .ascii)

        let gbkEnc = DetectedEncoding.gb18030.stringEncoding
        let gbk = "姓名,城市,金额\n张三,北京,100.5\n李四,上海,200\n".data(using: gbkEnc)!
        XCTAssertEqual(EncodingDetector.detect(sample: gbk), .gb18030)
    }

    func testDelimiterDetection() {
        let comma = "a,b,c\n1,2,3\n4,5,6\n".data(using: .utf8)!
        XCTAssertEqual(DelimiterDetector.detect(sample: comma, encoding: .ascii), .comma)

        let tsv = "a\tb\tc\n1\t2\t3\n4\t5\t6\n".data(using: .utf8)!
        XCTAssertEqual(DelimiterDetector.detect(sample: tsv, encoding: .ascii), .tab)

        let semi = "a;b;c\n\"1;1\";2;3\n4;5;6\n".data(using: .utf8)!
        XCTAssertEqual(DelimiterDetector.detect(sample: semi, encoding: .ascii), .semicolon)
    }

    func testByteParserQuotesAndGBK() {
        let row = "\"Alice, Bob\",\"He said \"\"Hi\"\"\",42\r\n".data(using: .utf8)!
        let fields = CSVByteParser.parseRow(row, delimiter: .comma, encoding: .utf8)
        XCTAssertEqual(fields, ["Alice, Bob", "He said \"Hi\"", "42"])

        let gbkEnc = DetectedEncoding.gb18030.stringEncoding
        let gbkRow = "香港,测试\"引号\",999\n".data(using: gbkEnc)!
        let gbkFields = CSVByteParser.parseRow(gbkRow, delimiter: .comma, encoding: .gb18030)
        XCTAssertEqual(gbkFields, ["香港", "测试\"引号\"", "999"])
    }

    func testSparseIndexAndMultiLineQuotedField() throws {
        let csv = """
        id,note,amount
        1,"line1
        line2",10
        2,"simple",20
        3,"comma,here",30
        """
        let url = tempDir.appendingPathComponent("multiline.csv")
        try csv.data(using: .utf8)!.write(to: url)

        let engine = try CSVSessionEngine(url: url)
        defer { engine.close() }
        let idx = try engine.buildFullIndex()
        XCTAssertEqual(idx.totalRows, 3)
        XCTAssertEqual(engine.row(atDisplayIndex: 0)[1], "line1\nline2")
        XCTAssertEqual(engine.row(atDisplayIndex: 1)[2], "20")
        XCTAssertEqual(engine.row(atDisplayIndex: 2)[1], "comma,here")
    }

    func testSearchFilterSortAndStats() throws {
        var lines = ["id,city,amount"]
        let cities = ["HK", "SZ", "SH", "BJ"]
        for i in 0..<200 {
            let city = cities[i % cities.count]
            let amount = (200 - i) * 10
            lines.append("\(i),\(city),\(amount)")
        }
        let url = tempDir.appendingPathComponent("data.csv")
        try lines.joined(separator: "\n").data(using: .utf8)!.write(to: url)

        let engine = try CSVSessionEngine(url: url)
        defer { engine.close() }
        let idx = try engine.buildFullIndex()
        XCTAssertEqual(idx.totalRows, 200)

        // Literal search
        let hitURL = tempDir.appendingPathComponent("hits.idx")
        let matchCount = try ParallelSearchEngine.search(
            query: SearchQuery(text: "HK", mode: .literal, caseSensitive: true, columnIndex: 1),
            reader: engine.reader,
            rowIndex: idx,
            encoding: .utf8,
            delimiter: .comma,
            outputURL: hitURL,
            isCancelled: { false },
            onProgress: { _ in }
        )
        XCTAssertEqual(matchCount, 50)

        // Regex search
        let regexCount = try ParallelSearchEngine.search(
            query: SearchQuery(text: "^19\\d$", mode: .regex, caseSensitive: false, columnIndex: 0),
            reader: engine.reader,
            rowIndex: idx,
            encoding: .utf8,
            delimiter: .comma,
            outputURL: hitURL,
            isCancelled: { false },
            onProgress: { _ in }
        )
        XCTAssertEqual(regexCount, 10)

        // Filter
        let filterURL = tempDir.appendingPathComponent("filter.idx")
        let filtered = try FilterEngine.apply(
            conditions: [FilterCondition(columnIndex: 2, op: .greaterThan, value: "1500")],
            reader: engine.reader,
            rowIndex: idx,
            encoding: .utf8,
            delimiter: .comma,
            outputURL: filterURL
        )
        XCTAssertEqual(filtered, 50) // amounts 2000 down to 1510 step 10

        // Sort ascending numeric on column 2
        let sortURL = tempDir.appendingPathComponent("order.idx")
        try ExternalSortEngine.sort(
            spec: SortSpec(columnIndex: 2, ascending: true, inferredType: .number),
            reader: engine.reader,
            rowIndex: idx,
            sourceProjection: nil,
            encoding: .utf8,
            delimiter: .comma,
            outputURL: sortURL,
            tempDirectory: tempDir
        )
        let sortProj = try RowProjectionStore(fileURL: sortURL)
        defer { sortProj.close() }
        engine.setSortProjection(sortProj)
        XCTAssertEqual(engine.row(atDisplayIndex: 0)[2], "10")
        XCTAssertEqual(engine.row(atDisplayIndex: 199)[2], "2000")

        // Column Stats
        let stats = try ColumnStatsEngine.compute(
            columnIndex: 2,
            columnName: "amount",
            reader: engine.reader,
            rowIndex: idx,
            encoding: .utf8,
            delimiter: .comma
        )
        XCTAssertEqual(stats.inferredType, .number)
        XCTAssertEqual(stats.totalCount, 200)
        XCTAssertEqual(stats.emptyCount, 0)
        XCTAssertEqual(stats.distinctCount, 200)
        XCTAssertEqual(stats.numericSummary?.min, 10)
        XCTAssertEqual(stats.numericSummary?.max, 2000)
        XCTAssertEqual(stats.numericSummary?.mean, 1005)
    }

    func testDeltaEditStoreAndStreamingExport() throws {
        let csv = "id,name,score\n1,Alice,10\n2,Bob,20\n"
        let url = tempDir.appendingPathComponent("orig.csv")
        try csv.data(using: .utf8)!.write(to: url)

        let engine = try CSVSessionEngine(url: url)
        defer { engine.close() }
        let idx = try engine.buildFullIndex()

        engine.editStore.updateCell(row: 1, col: 1, oldValue: "Bob", newValue: "Bobby, Jr.")
        XCTAssertEqual(engine.fullCellValue(rawRowIndex: 1, columnIndex: 1), "Bobby, Jr.")

        let exportedURL = tempDir.appendingPathComponent("exported.csv")
        try engine.editStore.exportMergedCSV(
            to: exportedURL,
            descriptor: engine.descriptor,
            reader: engine.reader,
            rowIndex: idx
        )
        let exportedText = try String(contentsOf: exportedURL, encoding: .utf8)
        XCTAssertTrue(exportedText.contains("\"Bobby, Jr.\""))
        XCTAssertTrue(exportedText.contains("1,Alice,10"))
    }
}
