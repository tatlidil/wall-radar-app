import Foundation
import simd
import RadarKit

/// A straight piece of the plan, measured from the mesh. x and z of the AR world frame.
public struct PlanLine: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable { case wall, door, window, object }
    public var a: SIMD2<Float>
    public var b: SIMD2<Float>
    /// Unit normal towards the side that was scanned (into the room).
    public var normal: SIMD2<Float>
    public var kind: Kind
    /// At how many of the slice heights this line was found.
    public var support: Int
    public var length: Float { simd_distance(a, b) }
    public init(a: SIMD2<Float>, b: SIMD2<Float>, normal: SIMD2<Float>, kind: Kind, support: Int = 1) {
        self.a = a; self.b = b; self.normal = normal; self.kind = kind; self.support = support
    }
}

/// Scanned area as cells of 10 cm.
public struct CoverageGrid: Sendable, Equatable {
    public static let cell: Float = 0.1
    public var origin: SIMD2<Float> = .zero
    public var width = 0
    public var height = 0
    public var covered: [Bool] = []
    public var blocked: [Bool] = []
    /// Room index, -1 for none.
    public var label: [Int16] = []

    public init() {}

    public func index(_ p: SIMD2<Float>) -> Int? {
        let c = ((p - origin) / Self.cell).rounded(.down)
        guard c.x >= 0, c.y >= 0, c.x < Float(width), c.y < Float(height) else { return nil }
        return Int(c.y) * width + Int(c.x)
    }
    public func isCovered(_ p: SIMD2<Float>) -> Bool { index(p).map { covered[$0] } ?? false }
    public func roomIndex(_ p: SIMD2<Float>) -> Int? { index(p).flatMap { label[$0] >= 0 ? Int(label[$0]) : nil } }
}

public struct RoomRegion: Sendable, Equatable, Identifiable {
    public var room: Room
    /// Outer edge of the largest connected floor piece. Empty when the mark lies outside the scan.
    public var outline: [SIMD2<Float>]
    /// Point well inside the room, for its label.
    public var anchor: SIMD2<Float>
    /// Square metres of scanned floor that belong to the room.
    public var area: Float
    public var id: UUID { room.id }
}

/// Everything the 2D plan and the wall finder need, derived from a mesh.
public struct HousePlan: Sendable, Equatable {
    public var lines: [PlanLine]
    public var regions: [RoomRegion]
    public var grid: CoverageGrid
    public var floorY: Float
    public var ceilingY: Float?
    /// Angle that turns the plan so its main walls run along the screen edges, radians.
    public var alignment: Float
    public var boundsMin: SIMD2<Float>
    public var boundsMax: SIMD2<Float>

    public var isEmpty: Bool { lines.isEmpty && !grid.covered.contains(true) }
    public func region(_ id: UUID) -> RoomRegion? { regions.first { $0.id == id } }
    public func room(at p: SIMD2<Float>) -> Room? { grid.roomIndex(p).map { regions[$0].room } }

    /// The shape shared with the other modules.
    public func shared(scannedAt: TimeInterval, simulated: Bool) -> FloorPlan {
        FloorPlan(rooms: regions.filter { $0.outline.count > 2 }.map { PlanRoom(room: $0.room, outline: $0.outline) },
                  scannedAt: scannedAt, simulated: simulated)
    }
}

public enum PlanExtractor {
    /// Slice heights above the floor. Above tables and sofas, below door heads (about 2 m).
    static let wallHeights: [Float] = [1.05, 1.25, 1.45, 1.65, 1.85]
    /// Below seat and coffee table tops, above rugs and skirting boards.
    static let objectHeight: Float = 0.3
    /// Half of a doorway: narrower passages separate rooms.
    static let neck: Float = 0.5

    public static func plan(_ mesh: ScanMesh, rooms: [MappedRoom]) -> HousePlan {
        let (floorY, ceilingY) = levels(mesh)
        var lines = wallLines(mesh, floorY: floorY)
        lines += objectLines(mesh, floorY: floorY, walls: lines)
        var grid = coverage(mesh, lines: lines)
        let regions = label(&grid, rooms: rooms)
        var lo = SIMD2<Float>(repeating: .infinity), hi = SIMD2<Float>(repeating: -.infinity)
        for l in lines { lo = simd_min(lo, simd_min(l.a, l.b)); hi = simd_max(hi, simd_max(l.a, l.b)) }
        for i in grid.covered.indices where grid.covered[i] {
            let p = grid.origin + SIMD2(Float(i % grid.width), Float(i / grid.width)) * CoverageGrid.cell
            lo = simd_min(lo, p); hi = simd_max(hi, p + CoverageGrid.cell)
        }
        if !(lo.x <= hi.x) { lo = .zero; hi = .zero }
        return HousePlan(lines: lines, regions: regions, grid: grid, floorY: floorY, ceilingY: ceilingY,
                         alignment: alignment(lines), boundsMin: lo, boundsMax: hi)
    }

    // MARK: Levels

    /// Floor: the lowest level with a serious share of the upward-facing area. Ceiling: the largest downward level above it.
    static func levels(_ mesh: ScanMesh) -> (floor: Float, ceiling: Float?) {
        let bin: Float = 0.04
        var up: [Int: Float] = [:], down: [Int: Float] = [:], floorClass: [Int: Float] = [:]
        for f in mesh.faces.indices {
            let n = mesh.areaNormal(f), l = simd_length(n)
            guard l > 1e-9, abs(n.y / l) > 0.9 else { continue }
            let (a, b, c) = mesh.corners(f)
            let k = Int(((a.y + b.y + c.y) / 3 / bin).rounded(.down))
            if n.y > 0 {
                up[k, default: 0] += l
                if mesh.classes[f] == .floor { floorClass[k, default: 0] += l }
            } else { down[k, default: 0] += l }
        }
        func level(_ h: [Int: Float], lowest: Bool, above: Float = -.infinity) -> Float? {
            // Three-bin window, so noise that straddles a bin edge does not split a level.
            let s = h.keys.filter { Float($0) * bin > above }.map { k in (k, (h[k - 1] ?? 0) + h[k]! + (h[k + 1] ?? 0)) }
            guard let top = s.map(\.1).max() else { return nil }
            let good = s.filter { $0.1 >= top * (lowest ? 0.3 : 0.99) }.map(\.0)
            guard var k = good.min() else { return nil }
            // Climb to the local peak from the first bin that qualified.
            while let here = h[k], let next = h[k + 1], next > here { k += 1 }
            var y: Float = 0, w: Float = 0
            for j in (k - 1)...(k + 1) { let v = h[j] ?? 0; y += (Float(j) + 0.5) * bin * v; w += v }
            return w > 0 ? y / w : nil
        }
        let floor = level(floorClass, lowest: true) ?? level(up, lowest: true) ?? (mesh.bounds.isEmpty ? 0 : mesh.bounds.min.y)
        return (floor, level(down, lowest: false, above: floor + 1.8))
    }

    // MARK: Lines

    struct Piece { var a: SIMD2<Float>; var b: SIMD2<Float>; var normal: SIMD2<Float>; var level: Int; var weight: [Float] }

    static func pieces(_ mesh: ScanMesh, y: Float, level: Int, tolerance: Float) -> [Piece] {
        let segs = MeshSlicer.slice(mesh, axis: 1, at: y).filter { abs($0.normal.y) < 0.7 }
        var out: [Piece] = []
        for chain in MeshSlicer.chains(segs) {
            var pts = chain.map { SIMD2(segs[$0].a.x, segs[$0].a.z) }
            pts.append(SIMD2(segs[chain.last!].b.x, segs[chain.last!].b.z))
            // A closed loop has equal ends, which Douglas-Peucker cannot use as a base line: cut it at the far point.
            var spans = [(0, pts.count - 1)]
            if simd_distance(pts[0], pts[pts.count - 1]) < 0.02, pts.count > 4 {
                let far = pts.indices.max { simd_distance_squared(pts[$0], pts[0]) < simd_distance_squared(pts[$1], pts[0]) }!
                spans = [(0, far), (far, pts.count - 1)]
            }
            for (s, e) in spans where e > s {
                let part = Array(pts[s...e])
                let keep = Polyline.simplify(part, tolerance: tolerance)
                for (i, j) in zip(keep, keep.dropFirst()) {
                    var w = [Float](repeating: 0, count: 8), n = SIMD2<Float>.zero
                    for k in i..<j {
                        let g = segs[chain[s + k]], l = simd_distance(g.a, g.b)
                        w[Int(g.cls.rawValue)] += l
                        n += SIMD2(g.normal.x, g.normal.z) * l
                    }
                    let d = part[j] - part[i]
                    guard simd_length(d) > 0.05 else { continue }
                    var m = simd_normalize(SIMD2(-d.y, d.x))
                    if simd_dot(m, n) < 0 { m = -m }
                    out.append(Piece(a: part[i], b: part[j], normal: m, level: level, weight: w))
                }
            }
        }
        return out
    }

    /// Collects pieces that lie on one line across all heights and joins them.
    static func fuse(_ all: [Piece], reach: Float, gap: Float, minLength: Float, levels: Int) -> [PlanLine] {
        // Where ARKit classified walls at all, an unclassified upright surface is more likely a wardrobe.
        let wallShare = all.reduce(Float(0)) { $0 + $1.weight[Int(SurfaceClass.wall.rawValue)] } / max(all.reduce(Float(0)) { $0 + $1.weight.reduce(0, +) }, 1e-6)
        let classified = wallShare > 0.15
        let order = all.indices.sorted { simd_distance(all[$0].a, all[$0].b) > simd_distance(all[$1].a, all[$1].b) }
        var used = [Bool](repeating: false, count: all.count)
        var out: [PlanLine] = []
        for seed in order where !used[seed] {
            guard simd_distance(all[seed].a, all[seed].b) >= 0.15 else { break }
            var p = (all[seed].a + all[seed].b) / 2, n = all[seed].normal
            var members: [Int] = []
            for _ in 0..<2 {
                members = all.indices.filter { i in
                    guard !used[i] else { return false }
                    let q = all[i], l = simd_distance(q.a, q.b)
                    return simd_dot(q.normal, n) > (l > 0.4 ? 0.97 : 0.88)
                        && abs(simd_dot(q.a - p, n)) < reach && abs(simd_dot(q.b - p, n)) < reach
                }
                // Length-weighted total least squares.
                var c = SIMD2<Float>.zero, w: Float = 0
                for i in members { let l = simd_distance(all[i].a, all[i].b); c += (all[i].a + all[i].b) / 2 * l; w += l }
                guard w > 0 else { break }
                c /= w
                var xx: Float = 0, xy: Float = 0, yy: Float = 0
                for i in members {
                    let l = simd_distance(all[i].a, all[i].b)
                    for q in [all[i].a - c, all[i].b - c] { xx += q.x * q.x * l; xy += q.x * q.y * l; yy += q.y * q.y * l }
                }
                let t = 0.5 * atan2(2 * xy, xx - yy)
                var m = SIMD2(-sin(t), cos(t))
                if simd_dot(m, n) < 0 { m = -m }
                p = c; n = m
            }
            used[seed] = true
            guard !members.isEmpty else { continue }
            for i in members { used[i] = true }
            let d = SIMD2(n.y, -n.x)
            let spans = members.map { i -> (lo: Float, hi: Float, i: Int) in
                let u = simd_dot(all[i].a - p, d), v = simd_dot(all[i].b - p, d)
                return (min(u, v), max(u, v), i)
            }.sorted { $0.lo < $1.lo }
            var run: [(lo: Float, hi: Float, i: Int)] = [], end = -Float.infinity
            func close() {
                guard let first = run.first, end - first.lo >= minLength else { return }
                var w = [Float](repeating: 0, count: 8)
                var perLevel = [Float](repeating: 0, count: levels)
                for r in run { for k in 0..<8 { w[k] += all[r.i].weight[k] }; perLevel[all[r.i].level] += r.hi - r.lo }
                // A height counts when it covers at least a third of the line.
                let support = perLevel.filter { $0 > (end - first.lo) * 0.33 }.count
                let total = max(w.reduce(0, +), 1e-6)
                func share(_ c: SurfaceClass) -> Float { w[Int(c.rawValue)] / total }
                let kind: PlanLine.Kind = share(.door) > 0.5 ? .door : share(.window) > 0.5 ? .window
                    : share(.wall) > 0.25 ? .wall
                    // Without classification, a long upright surface found at nearly every height is wall-like.
                    : (!classified && share(.none) > 0.8 && end - first.lo > 1 && support >= levels - 1 && levels > 2) ? .wall : .object
                out.append(PlanLine(a: p + d * first.lo, b: p + d * end, normal: n, kind: kind, support: support))
            }
            for s in spans {
                if s.lo > end + gap { close(); run = []; end = -.infinity }
                run.append(s); end = max(end, s.hi)
            }
            close()
        }
        return out
    }

    static func wallLines(_ mesh: ScanMesh, floorY: Float) -> [PlanLine] {
        var p: [Piece] = []
        for (i, h) in wallHeights.enumerated() { p += pieces(mesh, y: floorY + h, level: i, tolerance: 0.06) }
        // A gap up to 20 cm is scan noise; a doorway (60 cm and more) stays open.
        return fuse(p, reach: 0.07, gap: 0.2, minLength: 0.25, levels: wallHeights.count)
            .filter { $0.support >= 2 || $0.length > 1 }
    }

    static func objectLines(_ mesh: ScanMesh, floorY: Float, walls: [PlanLine]) -> [PlanLine] {
        let p = pieces(mesh, y: floorY + objectHeight, level: 0, tolerance: 0.07).filter { q in
            q.weight[Int(SurfaceClass.wall.rawValue)] < q.weight.reduce(0, +) * 0.5
        }
        return fuse(p, reach: 0.07, gap: 0.12, minLength: 0.2, levels: 1).compactMap { l in
            // Already drawn as part of a wall.
            let mid = (l.a + l.b) / 2
            if walls.contains(where: { Polyline.distance(mid, $0.a, $0.b) < 0.12 }) { return nil }
            var o = l; o.kind = .object; return o
        }
    }

    static func alignment(_ lines: [PlanLine]) -> Float {
        var s = SIMD2<Float>.zero
        for l in lines where l.kind != .object {
            let d = l.b - l.a, t = 4 * atan2(d.y, d.x)
            s += SIMD2(cos(t), sin(t)) * l.length
        }
        guard simd_length(s) > 0.01 else { return 0 }
        return -atan2(s.y, s.x) / 4
    }

    // MARK: Rooms

    static func coverage(_ mesh: ScanMesh, lines: [PlanLine]) -> CoverageGrid {
        var g = CoverageGrid()
        let b = mesh.bounds
        guard !b.isEmpty else { return g }
        let c = CoverageGrid.cell
        g.origin = SIMD2((b.min.x / c).rounded(.down) - 1, (b.min.z / c).rounded(.down) - 1) * c
        // 200 m a side is far beyond any home; a stray vertex must not allocate gigabytes.
        g.width = min(Int((b.max.x - g.origin.x) / c) + 3, 2000)
        g.height = min(Int((b.max.z - g.origin.y) / c) + 3, 2000)
        g.covered = [Bool](repeating: false, count: g.width * g.height)
        g.blocked = g.covered
        g.label = [Int16](repeating: -1, count: g.width * g.height)
        for f in mesh.faces.indices {
            let n = mesh.areaNormal(f), l = simd_length(n)
            guard l > 1e-9, abs(n.y / l) > 0.7 else { continue }
            let (p, q, r) = mesh.corners(f)
            let longest = max(simd_distance(p, q), simd_distance(q, r), simd_distance(r, p))
            let steps = max(1, Int((longest / (c * 0.7)).rounded(.up)))
            for i in 0...steps {
                for j in 0...(steps - i) {
                    let u = Float(i) / Float(steps), v = Float(j) / Float(steps)
                    let s = p + (q - p) * u + (r - p) * v
                    if let k = g.index(SIMD2(s.x, s.z)) { g.covered[k] = true }
                }
            }
        }
        // Close pinholes and the strips under furniture edges.
        for _ in 0..<2 {
            var next = g.covered
            for y in 1..<max(g.height - 1, 1) {
                for x in 1..<max(g.width - 1, 1) where !g.covered[y * g.width + x] {
                    var n = 0
                    for dy in -1...1 { for dx in -1...1 where g.covered[(y + dy) * g.width + x + dx] { n += 1 } }
                    if n >= 5 { next[y * g.width + x] = true }
                }
            }
            g.covered = next
        }
        for l in lines where l.kind != .object || l.support >= 3 {
            let steps = max(1, Int(l.length / (c * 0.4)))
            for i in 0...steps {
                if let k = g.index(l.a + (l.b - l.a) * (Float(i) / Float(steps))) { g.blocked[k] = true }
            }
        }
        return g
    }

    /// Distance to the nearest wall cell in units of a third of a cell (3-4 chamfer).
    static func wallDistance(_ g: CoverageGrid) -> [Int32] {
        let w = g.width, h = g.height
        var d = g.blocked.map { $0 ? Int32(0) : Int32(30_000) }
        func relax(_ i: Int, _ j: Int, _ c: Int32) { if d[j] + c < d[i] { d[i] = d[j] + c } }
        for y in 0..<h { for x in 0..<w {
            let i = y * w + x
            if x > 0 { relax(i, i - 1, 3) }
            if y > 0 { relax(i, i - w, 3); if x > 0 { relax(i, i - w - 1, 4) }; if x < w - 1 { relax(i, i - w + 1, 4) } }
        } }
        for y in stride(from: h - 1, through: 0, by: -1) { for x in stride(from: w - 1, through: 0, by: -1) {
            let i = y * w + x
            if x < w - 1 { relax(i, i + 1, 3) }
            if y < h - 1 { relax(i, i + w, 3); if x < w - 1 { relax(i, i + w + 1, 4) }; if x > 0 { relax(i, i + w - 1, 4) } }
        } }
        return d
    }

    /// Splits the scanned floor between the marked rooms. Every cell goes to the mark that reaches it through the
    /// widest passage, so two rooms meet in the doorway. A path that squeezed through a doorway may not widen
    /// again: an unmarked corridor stays unmarked instead of being given to its neighbour.
    static func label(_ g: inout CoverageGrid, rooms: [MappedRoom]) -> [RoomRegion] {
        let w = g.width, h = g.height
        guard w > 2, h > 2 else { return rooms.map { RoomRegion(room: $0.room, outline: [], anchor: .zero, area: 0) } }
        let dt = wallDistance(g)
        let unit = CoverageGrid.cell / 3
        let neckUnits = Int32(neck / unit), climb = Int32(0.07 / unit)
        let top = 60 // buckets above 2 m are equal
        var buckets = [[(Int, Int16)]](repeating: [], count: top + 1)
        var narrowest = [Int32](repeating: 0, count: w * h)
        func open(_ i: Int) -> Bool { g.covered[i] && !g.blocked[i] }
        func neighbours(_ i: Int) -> [Int] {
            let x = i % w, y = i / w
            var n: [Int] = []
            if x > 0 { n.append(i - 1) }; if x < w - 1 { n.append(i + 1) }
            if y > 0 { n.append(i - w) }; if y < h - 1 { n.append(i + w) }
            return n
        }
        for (r, room) in rooms.enumerated() {
            for mark in room.marks {
                guard var i = g.index(SIMD2(mark.x, mark.z)) else { continue }
                if !open(i) {
                    // The user may stand over a rug edge that was not scanned; take the nearest scanned cell.
                    let cx = i % w, cy = i / w
                    var best: (Int, Int)?
                    for y in max(0, cy - 6)...min(h - 1, cy + 6) { for x in max(0, cx - 6)...min(w - 1, cx + 6) where open(y * w + x) {
                        let q = (x - cx) * (x - cx) + (y - cy) * (y - cy)
                        if q < best?.0 ?? .max { best = (q, y * w + x) }
                    } }
                    guard let b = best else { continue }
                    i = b.1
                }
                // Start from the widest spot nearby, so a mark next to a wall does not count as a squeeze.
                // Diagonal steps matter: out of a corner the distance grows only along the diagonal.
                func around(_ i: Int) -> [Int] {
                    let x = i % w, y = i / w
                    guard x > 0, y > 0, x < w - 1, y < h - 1 else { return neighbours(i) }
                    return [i - w - 1, i - w, i - w + 1, i - 1, i + 1, i + w - 1, i + w, i + w + 1]
                }
                while let up = around(i).filter({ open($0) }).max(by: { dt[$0] < dt[$1] }), dt[up] > dt[i] { i = up }
                guard g.label[i] < 0 else { continue }
                g.label[i] = Int16(r); narrowest[i] = dt[i]
                buckets[min(Int(dt[i]), top)].append((i, Int16(r)))
            }
        }
        var level = top
        while level >= 0 {
            var head = 0
            while head < buckets[level].count {
                let (i, r) = buckets[level][head]; head += 1
                for n in neighbours(i) where g.label[n] < 0 && open(n) {
                    if narrowest[i] < neckUnits, dt[n] > narrowest[i] + climb { continue }
                    g.label[n] = r
                    narrowest[n] = min(narrowest[i], dt[n])
                    buckets[min(Int(narrowest[n]), level)].append((n, r))
                }
            }
            level -= 1
        }
        // Half of the wall cell belongs to the room; without this every room would lose a strip along its walls.
        let core = g.label
        for i in core.indices where core[i] < 0 && g.blocked[i] {
            if let n = neighbours(i).first(where: { core[$0] >= 0 }) { g.label[i] = core[n] }
        }
        return rooms.enumerated().map { r, room in region(g, Int16(r), room, dt) }
    }

    private static func region(_ g: CoverageGrid, _ r: Int16, _ room: MappedRoom, _ dt: [Int32]) -> RoomRegion {
        let w = g.width, h = g.height
        var seen = [Bool](repeating: false, count: w * h)
        var best: [Int] = [], count = 0
        for i in g.label.indices where g.label[i] == r {
            count += 1
            if seen[i] { continue }
            var comp = [i], head = 0
            seen[i] = true
            while head < comp.count {
                let c = comp[head]; head += 1
                for n in [c - 1, c + 1, c - w, c + w] where n >= 0 && n < w * h && !seen[n] && g.label[n] == r {
                    seen[n] = true; comp.append(n)
                }
            }
            if comp.count > best.count { best = comp }
        }
        guard !best.isEmpty else { return RoomRegion(room: room.room, outline: [], anchor: .zero, area: 0) }
        let inside = Set(best)
        // Directed cell edges with the region on one side; chained they give the outline.
        var next: [Int: [Int]] = [:]
        let W = w + 1
        for i in best {
            let x = i % w, y = i / w, a = y * W + x
            if !inside.contains(i - w) { next[a, default: []].append(a + 1) }
            if !inside.contains(i + 1) || x == w - 1 { next[a + 1, default: []].append(a + 1 + W) }
            if !inside.contains(i + w) { next[a + 1 + W, default: []].append(a + W) }
            if !inside.contains(i - 1) || x == 0 { next[a + W, default: []].append(a) }
        }
        func point(_ v: Int) -> SIMD2<Float> { g.origin + SIMD2(Float(v % W), Float(v / W)) * CoverageGrid.cell }
        var outer: [SIMD2<Float>] = [], outerArea: Float = 0
        while let start = next.keys.min() {
            var ring: [Int] = [], v = start, from = -1
            repeat {
                ring.append(v)
                guard var options = next[v], !options.isEmpty else { break }
                // Two cells touching at a corner: turn towards the own cell so the ring does not cross itself.
                var pick = 0
                if options.count > 1, from >= 0 {
                    let d = v - from
                    let right = d == 1 ? W : d == W ? -1 : d == -1 ? -W : 1
                    pick = options.firstIndex(of: v + right) ?? 0
                }
                let n = options.remove(at: pick)
                next[v] = options.isEmpty ? nil : options
                from = v; v = n
            } while v != start
            let pts = ring.map(point), a = abs(Polyline.area(pts))
            if a > outerArea { outerArea = a; outer = pts }
        }
        let anchor = best.max { dt[$0] < dt[$1] }!
        let simple = Polyline.simplifyRing(outer, tolerance: 0.09)
        return RoomRegion(room: room.room, outline: Polyline.crossesItself(simple) ? outer : simple,
                          anchor: g.origin + (SIMD2(Float(anchor % w), Float(anchor / w)) + 0.5) * CoverageGrid.cell,
                          area: Float(count) * CoverageGrid.cell * CoverageGrid.cell)
    }
}
