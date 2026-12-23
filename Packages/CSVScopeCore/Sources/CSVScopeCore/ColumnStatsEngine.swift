import Foundation

/// Streaming single-pass column statistics engine:
/// - Mean / StdDev / Min / Max / Sum via Welford's online algorithm (O(1) memory)
/// - Approximate distinct count via HyperLogLog (p=14 -> 16 KB registers, ~0.8% std error)
/// - Approximate P50/P95/P99 via deterministic bounded reservoir sampling (4,096 values)
/// - Top-K frequent values: exact when distinct <= 10,000, Space-Saving sketch otherwise
public enum ColumnStatsEngine {
    private static let exactDistinctCap = 10_000
    private static let spaceSavingCapacity = 256
    private static let quantileReservoirCapacity = 4_096

    public static func compute(
        columnIndex: Int,
        columnName: String,
        reader: ChunkedFileReader,
        rowIndex: SparseRowIndex,
        encoding: DetectedEncoding,
        delimiter: CSVDelimiter,
        isCancelled: @Sendable () -> Bool = { false },
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) throws -> ColumnStats {
        let totalRows = rowIndex.totalRows
        var nonEmpty: UInt64 = 0
        var empty: UInt64 = 0

        // Welford numeric state
        var numCount: UInt64 = 0
        var numMean: Double = 0
        var numM2: Double = 0
        var numSum: Double = 0
        var numMin: Double = .infinity
        var numMax: Double = -.infinity

        // Reservoir for P50/P95/P99
        var reservoir: [Double] = []
        reservoir.reserveCapacity(quantileReservoirCapacity)
        var rngState: UInt64 = 0x9E37_79B9_7F4A_7C15

        // String min/max
        var textMin: String?
        var textMax: String?

        // HyperLogLog + exact small-cardinality tracker
        var hll = HyperLogLog()
        var exactCounts: [String: UInt64] = [:]
        var topApprox = false
        var spaceSaving: [String: UInt64] = [:]

        // Batch scanning
        let batchRows = 256
        var r: UInt64 = 0
        var boolCount: UInt64 = 0

        while r < totalRows {
            if isCancelled() {
                throw CSVScopeError.cancelled
            }
            let batchEnd = min(totalRows, r + UInt64(batchRows))
            let firstRange = try rowIndex.byteRange(for: r)
            let lastRange = try rowIndex.byteRange(for: batchEnd - 1)
            let batchData = try reader.readRange(ByteRange(start: firstRange.start, end: lastRange.end))
            let baseStart = firstRange.start

            batchData.withUnsafeBytes { batchRaw in
                var cur = r
                while cur < batchEnd {
                    if let rowRange = try? rowIndex.byteRange(for: cur) {
                        let relStart = Int(clamping: rowRange.start - baseStart)
                        let relEnd = Int(clamping: rowRange.end - baseStart)
                        if relStart >= 0 && relEnd <= batchRaw.count && relEnd >= relStart {
                            let slice = UnsafeRawBufferPointer(rebasing: batchRaw[relStart..<relEnd])
                            let rawVal = CSVByteParser.extractField(at: columnIndex, in: slice, delimiter: delimiter, encoding: encoding) ?? ""
                            let val = rawVal.trimmingCharacters(in: .whitespacesAndNewlines)

                            if val.isEmpty {
                                empty += 1
                            } else {
                                nonEmpty += 1
                                hll.insert(val)

                                // Text min/max (bounded to prevent single huge string dominating memory)
                                let bounded = val.count > 128 ? String(val.prefix(128)) : val
                                if textMin == nil || bounded < textMin! { textMin = bounded }
                                if textMax == nil || bounded > textMax! { textMax = bounded }

                                // Distinct / Top-K
                                if !topApprox {
                                    if let c = exactCounts[bounded] {
                                        exactCounts[bounded] = c + 1
                                    } else if exactCounts.count < exactDistinctCap {
                                        exactCounts[bounded] = 1
                                    } else {
                                        // Switch to Space-Saving sketch
                                        topApprox = true
                                        let seeded = exactCounts.sorted { $0.value > $1.value }.prefix(spaceSavingCapacity)
                                        for (k, v) in seeded { spaceSaving[k] = v }
                                        exactCounts.removeAll(keepingCapacity: false)
                                        updateSpaceSaving(&spaceSaving, key: bounded, capacity: spaceSavingCapacity)
                                    }
                                } else {
                                    updateSpaceSaving(&spaceSaving, key: bounded, capacity: spaceSavingCapacity)
                                }

                                // Numeric online stats
                                if let d = Double(val), d.isFinite {
                                    numCount += 1
                                    numSum += d
                                    if d < numMin { numMin = d }
                                    if d > numMax { numMax = d }
                                    let delta = d - numMean
                                    numMean += delta / Double(numCount)
                                    let delta2 = d - numMean
                                    numM2 += delta * delta2

                                    // Deterministic LCG reservoir sampling
                                    if reservoir.count < quantileReservoirCapacity {
                                        reservoir.append(d)
                                    } else {
                                        rngState = rngState &* 6364136223846793005 &+ 1442695040888963407
                                        let j = rngState % numCount
                                        if j < UInt64(quantileReservoirCapacity) {
                                            reservoir[Int(j)] = d
                                        }
                                    }
                                }

                                let low = val.lowercased()
                                if low == "true" || low == "false" {
                                    boolCount += 1
                                }
                            }
                        }
                    }
                    cur += 1
                }
            }

            r = batchEnd
            if totalRows > 0 && r % 20_000 == 0 {
                onProgress?(Double(r) / Double(totalRows))
            }
        }

        // Infer type
        let inferredType: ColumnDataType
        if nonEmpty == 0 {
            inferredType = .text
        } else if Double(numCount) / Double(nonEmpty) >= 0.85 {
            inferredType = .number
        } else if Double(boolCount) / Double(nonEmpty) >= 0.90 {
            inferredType = .boolean
        } else {
            inferredType = .text
        }

        let numericSummary: NumericSummary?
        if inferredType == .number && numCount > 0 {
            let variance = numCount > 1 ? numM2 / Double(numCount - 1) : 0
            reservoir.sort()
            func quantile(_ p: Double) -> Double {
                guard !reservoir.isEmpty else { return 0 }
                let idx = min(reservoir.count - 1, max(0, Int((Double(reservoir.count - 1) * p).rounded())))
                return reservoir[idx]
            }
            numericSummary = NumericSummary(
                min: numMin,
                max: numMax,
                sum: numSum,
                mean: numMean,
                stdDev: variance.squareRoot(),
                p50: quantile(0.50),
                p95: quantile(0.95),
                p99: quantile(0.99)
            )
        } else {
            numericSummary = nil
        }

        let distinctCount: UInt64
        let isDistinctApprox: Bool
        let topPairs: [(String, UInt64)]
        if !topApprox {
            distinctCount = UInt64(exactCounts.count)
            isDistinctApprox = false
            topPairs = exactCounts.sorted { $0.value > $1.value }.prefix(10).map { ($0.key, $0.value) }
        } else {
            distinctCount = hll.estimate()
            isDistinctApprox = true
            topPairs = spaceSaving.sorted { $0.value > $1.value }.prefix(10).map { ($0.key, $0.value) }
        }

        onProgress?(1.0)

        return ColumnStats(
            columnIndex: columnIndex,
            columnName: columnName,
            inferredType: inferredType,
            totalCount: totalRows,
            nonEmptyCount: nonEmpty,
            emptyCount: empty,
            distinctCount: distinctCount,
            isDistinctApproximate: isDistinctApprox,
            minValue: inferredType == .number && numCount > 0 ? formatNumber(numMin) : textMin,
            maxValue: inferredType == .number && numCount > 0 ? formatNumber(numMax) : textMax,
            numericSummary: numericSummary,
            topValues: topPairs.map { ValueFrequency(value: $0.0, count: $0.1) },
            isTopValuesApproximate: topApprox
        )
    }

    private static func updateSpaceSaving(_ counters: inout [String: UInt64], key: String, capacity: Int) {
        if let c = counters[key] {
            counters[key] = c + 1
        } else if counters.count < capacity {
            counters[key] = 1
        } else if let minEntry = counters.min(by: { $0.value < $1.value }) {
            counters.removeValue(forKey: minEntry.key)
            counters[key] = minEntry.value + 1
        }
    }

    private static func formatNumber(_ v: Double) -> String {
        if v.rounded() == v && abs(v) < 1e15 {
            return String(format: "%.0f", v)
        }
        return String(format: "%.4g", v)
    }

    /// Compact 16 KB HyperLogLog sketch (p = 14, m = 16,384 registers).
    private struct HyperLogLog {
        private static let p = 14
        private static let m = 1 << p
        private static let alpha: Double = 0.7213 / (1.0 + 1.079 / Double(m))
        private var registers = [UInt8](repeating: 0, count: m)

        mutating func insert(_ value: String) {
            let hash = fnv1a64(value)
            let bucket = Int(hash >> (64 - Self.p))
            let remainder = (hash << Self.p) | (1 << (Self.p - 1))
            let rho = UInt8(min(64, remainder.leadingZeroBitCount + 1))
            if rho > registers[bucket] {
                registers[bucket] = rho
            }
        }

        func estimate() -> UInt64 {
            var invSum: Double = 0
            var zeros = 0
            for r in registers {
                if r == 0 { zeros += 1 }
                invSum += pow(2.0, -Double(r))
            }
            let raw = Self.alpha * Double(Self.m * Self.m) / invSum
            if raw <= 2.5 * Double(Self.m) && zeros > 0 {
                return UInt64((Double(Self.m) * log(Double(Self.m) / Double(zeros))).rounded())
            }
            return UInt64(max(0, raw.rounded()))
        }

        private func fnv1a64(_ s: String) -> UInt64 {
            var h: UInt64 = 14_695_981_039_346_656_037
            for b in s.utf8 {
                h ^= UInt64(b)
                h = h &* 1_099_511_628_211
            }
            return h
        }
    }
}
