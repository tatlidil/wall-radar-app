import Foundation
import simd

/// Upright mask of one subject, row 0 on top.
public struct SubjectMask: Sendable {
    public var width: Int
    public var height: Int
    public var isInside: [Bool]
    public init(width: Int, height: Int, isInside: [Bool]) {
        precondition(isInside.count == width * height)
        self.width = width; self.height = height; self.isInside = isInside
    }
}

public struct MeasuredShape: Sendable, Equatable {
    /// Same convention as `TrackedSubject.outline`.
    public var outline: [SIMD2<Float>]
    /// Box of the shape in the image, upright normalised, origin top left.
    public var box: ImageBox
    public var foot: SIMD2<Float>
    public var top: SIMD2<Float>
    /// Points well inside the shape, for reading LiDAR depth.
    public var interior: [SIMD2<Float>]
}

public enum MaskOutline {
    /// Outline of the largest connected piece of the mask inside `box` (slightly enlarged). nil when the mask does
    /// not really belong to the detection in `box`; then nothing must be drawn.
    public static func measure(_ mask: SubjectMask, detection box: ImageBox, points: Int = 40) -> MeasuredShape? {
        let w = mask.width, h = mask.height
        guard w > 2, h > 2 else { return nil }
        let clip = box.grown(by: 0.08)
        let x0 = max(Int(clip.minX * Float(w)), 0), x1 = min(Int((clip.maxX * Float(w)).rounded(.up)), w)
        let y0 = max(Int(clip.minY * Float(h)), 0), y1 = min(Int((clip.maxY * Float(h)).rounded(.up)), h)
        guard x1 - x0 > 2, y1 - y0 > 2 else { return nil }
        // Work on a copy with a one-pixel empty border, so tracing never leaves the grid.
        let gw = x1 - x0 + 2, gh = y1 - y0 + 2
        var grid = [Bool](repeating: false, count: gw * gh)
        var clipped = 0
        for y in y0..<y1 { for x in x0..<x1 where mask.isInside[y * w + x] { grid[(y - y0 + 1) * gw + x - x0 + 1] = true; clipped += 1 } }
        // A mask that mostly lies outside the detection belongs to something else, e.g. the sofa the cat sits on.
        let total = mask.isInside.reduce(0) { $0 + ($1 ? 1 : 0) }
        guard clipped * 2 >= total, let piece = largestPiece(grid, width: gw, height: gh) else { return nil }

        var minX = gw, maxX = 0, minY = gh, maxY = 0
        for index in piece { let x = index % gw, y = index / gw; minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y) }
        func normalised(_ x: Float, _ y: Float) -> SIMD2<Float> { SIMD2((x - 1 + Float(x0)) / Float(w), (y - 1 + Float(y0)) / Float(h)) }
        let low = normalised(Float(minX), Float(minY)), high = normalised(Float(maxX + 1), Float(maxY + 1))
        let shapeBox = ImageBox(minX: low.x, minY: low.y, maxX: high.x, maxY: high.y)
        guard piece.count >= 30, shapeBox.overlap(box) >= 0.4 else { return nil }

        var inside = [Bool](repeating: false, count: gw * gh)
        for index in piece { inside[index] = true }
        let contour = simplify(trace(inside, width: gw, start: piece.min()!), to: points)
        guard contour.count >= 3 else { return nil }
        let spanX = Float(maxX - minX), spanY = Float(maxY - minY)
        guard spanX > 0, spanY > 0 else { return nil }
        let outline = contour.map { SIMD2(($0.x - Float(minX)) / spanX - 0.5, 1 - ($0.y - Float(minY)) / spanY) }

        func bandCentre(_ rows: ClosedRange<Int>) -> Float {
            var left = gw, right = 0
            for index in piece where rows.contains(index / gw) { left = min(left, index % gw); right = max(right, index % gw) }
            return Float(left + right + 1) / 2
        }
        let band = max((maxY - minY) / 25, 1)
        let foot = normalised(bandCentre(maxY - band...maxY), Float(maxY + 1))
        let top = normalised(bandCentre(minY...minY + band), Float(minY))
        return MeasuredShape(outline: outline, box: shapeBox, foot: foot, top: top,
                             interior: interior(inside, width: gw, height: gh, count: piece.count).map { normalised(Float($0.0) + 0.5, Float($0.1) + 0.5) })
    }

    private static func largestPiece(_ grid: [Bool], width: Int, height: Int) -> [Int]? {
        var seen = grid.map { !$0 }
        var best: [Int] = []
        for start in grid.indices where !seen[start] {
            var piece = [start], cursor = 0
            seen[start] = true
            while cursor < piece.count {
                let index = piece[cursor]; cursor += 1
                for next in [index - 1, index + 1, index - width, index + width] where !seen[next] { seen[next] = true; piece.append(next) }
            }
            if piece.count > best.count { best = piece }
        }
        return best.isEmpty ? nil : best
    }

    /// Moore boundary tracing of the outer edge, clockwise from the topmost-leftmost cell.
    private static func trace(_ inside: [Bool], width: Int, start: Int) -> [SIMD2<Float>] {
        let steps = [1, 1 + width, width, width - 1, -1, -1 - width, -width, 1 - width] // E SE S SW W NW N NE
        var contour: [Int] = [start]
        var current = start, direction = 0
        // The start is reached again in the same direction at the latest after visiting every cell from each side.
        for _ in 0..<(inside.count * 4) {
            var moved = false
            for turn in 0..<8 {
                let candidate = (direction + 6 + turn) % 8
                let next = current + steps[candidate]
                if inside[next] { current = next; direction = candidate; moved = true; break }
            }
            guard moved, current != start else { break }
            contour.append(current)
        }
        return contour.map { SIMD2(Float($0 % width), Float($0 / width)) }
    }

    /// Visvalingam-Whyatt on a closed polygon: repeatedly drops the corner that changes the area least.
    static func simplify(_ polygon: [SIMD2<Float>], to count: Int) -> [SIMD2<Float>] {
        var points = polygon
        // A cheap first pass keeps the quadratic part small.
        if points.count > 600 { let step = Double(points.count) / 600; points = (0..<600).map { points[Int(Double($0) * step)] } }
        func area(_ i: Int) -> Float {
            let a = points[(i + points.count - 1) % points.count], b = points[i], c = points[(i + 1) % points.count]
            return abs((b.x - a.x) * (c.y - a.y) - (c.x - a.x) * (b.y - a.y))
        }
        while points.count > max(count, 3) {
            var smallest = 0, value = Float.infinity
            for i in points.indices { let a = area(i); if a < value { value = a; smallest = i } }
            points.remove(at: smallest)
        }
        return points
    }

    /// Up to about 60 cells whose surroundings are inside too.
    private static func interior(_ inside: [Bool], width: Int, height: Int, count: Int) -> [(Int, Int)] {
        let margin = max(Int(Float(count).squareRoot() / 12), 1)
        let step = max(Int((Float(count) / 60).squareRoot()), 1)
        var result: [(Int, Int)] = []
        for y in stride(from: margin, to: height - margin, by: step) {
            for x in stride(from: margin, to: width - margin, by: step)
            where inside[y * width + x] && inside[y * width + x - margin] && inside[y * width + x + margin]
                && inside[(y - margin) * width + x] && inside[(y + margin) * width + x] { result.append((x, y)) }
        }
        return result
    }
}
