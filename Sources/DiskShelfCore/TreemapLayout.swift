import Foundation

public enum TreemapMetric: String, Sendable, CaseIterable {
    case physical
    case logical
}

public struct TreemapRect: Sendable, Equatable, Hashable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var area: Double { width * height }
}

public struct TreemapBlock: Sendable, Equatable {
    public var rect: TreemapRect
    public var entry: Entry?
    public var aggregateCount: Int
    public var isAggregate: Bool

    public init(rect: TreemapRect, entry: Entry?, aggregateCount: Int = 0, isAggregate: Bool = false) {
        self.rect = rect
        self.entry = entry
        self.aggregateCount = aggregateCount
        self.isAggregate = isAggregate
    }
}

public enum TreemapLayout {
    private struct LayoutItem {
        var entry: Entry?
        var value: Double
        var aggregateCount: Int
    }

    public static func value(for entry: Entry, metric: TreemapMetric) -> Int64 {
        switch metric {
        case .physical: return max(0, entry.physicalSize)
        case .logical: return max(0, entry.logicalSize)
        }
    }

    public static func layout(
        entries: [Entry],
        metric: TreemapMetric,
        width: Double,
        height: Double,
        maxItems: Int = 200
    ) -> [TreemapBlock] {
        guard width > 0, height > 0, maxItems > 0 else { return [] }
        let candidates = entries
            .filter { !$0.isTombstone && value(for: $0, metric: metric) > 0 }
            .sorted {
                let lv = value(for: $0, metric: metric)
                let rv = value(for: $1, metric: metric)
                if lv != rv { return lv > rv }
                return $0.relativePath < $1.relativePath
            }
        guard !candidates.isEmpty else { return [] }

        var layoutItems: [LayoutItem] = []
        if candidates.count <= maxItems {
            layoutItems = candidates.map {
                LayoutItem(entry: $0, value: Double(value(for: $0, metric: metric)), aggregateCount: 0)
            }
        } else {
            let kept = candidates.prefix(maxItems - 1)
            let rest = candidates.dropFirst(maxItems - 1)
            layoutItems = kept.map {
                LayoutItem(entry: $0, value: Double(value(for: $0, metric: metric)), aggregateCount: 0)
            }
            let restValue = rest.reduce(0.0) { $0 + Double(value(for: $1, metric: metric)) }
            layoutItems.append(LayoutItem(entry: nil, value: restValue, aggregateCount: rest.count))
        }

        let totalValue = layoutItems.reduce(0.0) { $0 + $1.value }
        guard totalValue > 0 else { return [] }
        let totalArea = width * height
        let scaled = layoutItems.map { LayoutItem(entry: $0.entry, value: $0.value / totalValue * totalArea, aggregateCount: $0.aggregateCount) }

        var result: [TreemapBlock] = []
        var remaining = TreemapRect(x: 0, y: 0, width: width, height: height)
        var index = 0
        while index < scaled.count {
            let shortSide = min(remaining.width, remaining.height)
            guard shortSide > 0 else { break }
            var row: [LayoutItem] = [scaled[index]]
            index += 1
            while index < scaled.count {
                let candidate = scaled[index]
                let currentWorst = worstAspect(row, shortSide: shortSide)
                let nextWorst = worstAspect(row + [candidate], shortSide: shortSide)
                if nextWorst <= currentWorst {
                    row.append(candidate)
                    index += 1
                } else {
                    break
                }
            }
            let rowArea = row.reduce(0.0) { $0 + $1.value }
            if remaining.width >= remaining.height {
                let rowWidth = rowArea / remaining.height
                var y = remaining.y
                for item in row {
                    let itemHeight = rowWidth > 0 ? item.value / rowWidth : 0
                    let rect = TreemapRect(x: remaining.x, y: y, width: rowWidth, height: itemHeight)
                    result.append(block(for: item, rect: rect))
                    y += itemHeight
                }
                remaining.x += rowWidth
                remaining.width -= rowWidth
            } else {
                let rowHeight = rowArea / remaining.width
                var x = remaining.x
                for item in row {
                    let itemWidth = rowHeight > 0 ? item.value / rowHeight : 0
                    let rect = TreemapRect(x: x, y: remaining.y, width: itemWidth, height: rowHeight)
                    result.append(block(for: item, rect: rect))
                    x += itemWidth
                }
                remaining.y += rowHeight
                remaining.height -= rowHeight
            }
        }
        return result
    }

    private static func block(for item: LayoutItem, rect: TreemapRect) -> TreemapBlock {
        if let entry = item.entry {
            return TreemapBlock(rect: rect, entry: entry, aggregateCount: 0, isAggregate: false)
        }
        return TreemapBlock(rect: rect, entry: nil, aggregateCount: item.aggregateCount, isAggregate: true)
    }

    private static func worstAspect(_ row: [LayoutItem], shortSide: Double) -> Double {
        guard let maxArea = row.map(\.value).max(), let minArea = row.map(\.value).min(), maxArea > 0, minArea > 0, shortSide > 0 else {
            return .infinity
        }
        let sum = row.reduce(0.0) { $0 + $1.value }
        guard sum > 0 else { return .infinity }
        let sideSquared = shortSide * shortSide
        let sumSquared = sum * sum
        return max((sideSquared * maxArea) / sumSquared, sumSquared / (sideSquared * minArea))
    }
}

public enum KindPalette {
    public static let hexColors: [String] = [
        "#4E79A7", "#F28E2B", "#59A14F", "#E15759", "#B07AA1",
        "#76B7B2", "#EDC948", "#9C755F", "#FF9DA7", "#BAB0AC",
        "#8C6D31", "#4C78A8", "#72B7B2", "#54A24B", "#EECA3B"
    ]

    public static func colorIndex(for kind: String) -> Int {
        var hash: UInt64 = 1469598103934665603
        for byte in kind.lowercased().utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return Int(hash % UInt64(hexColors.count))
    }
}
