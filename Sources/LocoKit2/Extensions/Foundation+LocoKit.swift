//
//  Created by Matt Greenfield on 10/3/24.
//

import Foundation

extension Collection {
    subscript(safe index: Index) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

extension Array {
    func chunked(into size: Int) -> [[Element]] {
        return stride(from: 0, to: count, by: size).map {
            Array(self[$0 ..< Swift.min($0 + size, count)])
        }
    }

    var second: Element? {
        guard count > 1 else { return nil }
        return self[1]
    }

    var secondToLast: Element? {
        guard count > 1 else { return nil }
        return self[count - 2]
    }

    var penultimate: Element? {
        return secondToLast
    }
}

extension Array where Element: BinaryFloatingPoint {
    func mean() -> Element {
        guard !isEmpty else { return 0 }
        return reduce(0, +) / Element(count)
    }

    func standardDeviation() -> Element {
        guard count > 1 else { return 0 }
        return meanAndStandardDeviation().standardDeviation
    }

    func meanAndStandardDeviation() -> (mean: Element, standardDeviation: Element) {
        guard !isEmpty else { return (0, 0) }
        let mean = self.mean()
        guard count > 1 else { return (mean, 0) }
        let sumOfSquaredDifferences = reduce(0) { $0 + (($1 - mean) * ($1 - mean)) }
        let standardDeviation = sqrt(sumOfSquaredDifferences / Element(count - 1))
        return (mean, standardDeviation)
    }
}

extension Array where Element: AdditiveArithmetic {
    func sum() -> Element {
        reduce(.zero, +)
    }
}

extension Array where Element: Hashable & RawRepresentable, Element.RawValue: Comparable {
    /// The most frequent element. A tie goes to the lower raw value, so the answer depends only on
    /// what the array holds: the same in every pass, in every process and for any order of the
    /// elements. It used to be `Dictionary.max` alone, which breaks a tie by the dictionary's hash
    /// order, and that order differs between processes and can differ between two dictionaries built
    /// the same way. The one caller is a trip's type from its samples' types (BIG-614 review).
    func mode() -> Element? {
        let counts = self.reduce(into: [Element: Int]()) { counts, element in
            counts[element, default: 0] += 1
        }
        return counts.max { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value < rhs.value }
            return lhs.key.rawValue > rhs.key.rawValue
        }?.key
    }
}

extension Comparable {
    mutating func clamp(min: Self, max: Self) {
        if self < min { self = min }
        if self > max { self = max }
    }

    func clamped(min: Self, max: Self) -> Self {
        if self < min { return min }
        if self > max { return max }
        return self
    }
}

extension String {
    /// nil when empty, else self. Normalises empty-string values that would otherwise
    /// violate length-CHECK constraints (treats "" the same as a missing value).
    var nonEmpty: String? { isEmpty ? nil : self }

    func deletingPrefix(_ prefix: String) -> String {
        guard self.hasPrefix(prefix) else { return self }
        return String(self.dropFirst(prefix.count))
    }

    func appendLineTo(_ url: URL) throws {
        try (self + "\n").appendTo(url)
    }

    func appendTo(_ url: URL) throws {
        let data = data(using: .utf8)!
        try data.append(to: url)
    }
}

extension Data {
    func append(to url: URL) throws {
        if let fileHandle = try? FileHandle(forWritingTo: url) {
            defer { try? fileHandle.close() }
            try fileHandle.seekToEnd()
            try fileHandle.write(contentsOf: self)
        } else {
            try write(to: url)
        }
    }
    
    func appendLine(to url: URL) throws {
        let withNewline = "\n".data(using: .utf8)! + self
        try withNewline.append(to: url)
    }
}

extension FileHandle {
    func readLine() throws -> String? {
        var lineData = Data()
        let bufferSize = 1024

        while true {
            guard let data = try read(upToCount: bufferSize) else {
                return lineData.isEmpty ? nil : String(data: lineData, encoding: .utf8) ?? String(decoding: lineData, as: UTF8.self)
            }

            if let newlineIndex = data.firstIndex(of: 0x0A) {
                lineData.append(data[data.startIndex..<newlineIndex])

                // seek to byte after newline
                let startPosition = try offset() - UInt64(data.count)
                let bytesConsumed = data.distance(from: data.startIndex, to: newlineIndex) + 1
                try seek(toOffset: startPosition + UInt64(bytesConsumed))

                return String(data: lineData, encoding: .utf8) ?? String(decoding: lineData, as: UTF8.self)
            }

            lineData.append(data)

            if data.count < bufferSize {
                return lineData.isEmpty ? nil : String(data: lineData, encoding: .utf8) ?? String(decoding: lineData, as: UTF8.self)
            }
        }
    }
}
