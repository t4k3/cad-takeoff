import Foundation

/// Whether two meshes are the same shape, for checking a body rebuilt from a Fusion history
/// against the mesh Fusion made of it. Volume and extent alone let a small missing feature
/// through (a hole in a large plate changes neither by much); here every facet of one mesh must
/// lie on a facet of the other that faces the same way. The orientation is what finds a missing
/// hole in thin sheet, a missing chamfer or round: their walls are close to the faces next to
/// them, but turned.
enum MeshDeviation {
    struct Result: Sendable {
        /// Area (mm²) of the facets with no counterpart, out of `total` (both meshes).
        var missed = 0.0
        var total = 0.0
        /// Middle of the largest facet with no counterpart.
        var worst: Vec3?
        fileprivate var worstArea = 0.0

        /// The same shape: next to nothing left over (slivers of the tessellation aside).
        var matches: Bool { missed <= max(0.5, 1e-5 * total) }
    }

    /// The tolerance for two tessellations of the same body of this size: curved faces are cut
    /// into flat facets differently by Fusion and by this kernel.
    static func tolerance(for mesh: Mesh) -> Double {
        guard let b = mesh.bounds else { return 0.05 }
        return max(0.05, 2e-3 * (b.max - b.min).length)
    }

    static func compare(_ a: Mesh, _ b: Mesh, tolerance: Double) -> Result {
        var result = Result()
        oneWay(a, onto: b, tolerance: tolerance, into: &result)
        oneWay(b, onto: a, tolerance: tolerance, into: &result)
        return result
    }

    /// Facets of `target` by the cells of a grid they reach (grown by the tolerance), with their
    /// corners and normal: the facets within the tolerance of a point are all in the point's cell.
    private struct Grid {
        var lo = Vec3(0, 0, 0)
        var cell = 1.0
        var n = (x: 1, y: 1, z: 1)
        var cells: [Int: [Int32]] = [:]
        var corners: [(Vec3, Vec3, Vec3)] = []
        var normals: [Vec3] = []

        init(_ mesh: Mesh, tolerance: Double) {
            guard let b = mesh.bounds else { return }
            let size = b.max - b.min
            cell = max(2 * tolerance, max(size.x, max(size.y, size.z)) / 48, 1e-6)
            lo = b.min - Vec3(tolerance, tolerance, tolerance)
            n = (Int((size.x + 2 * tolerance) / cell) + 1, Int((size.y + 2 * tolerance) / cell) + 1, Int((size.z + 2 * tolerance) / cell) + 1)
            for t in 0..<mesh.triangleCount {
                let (p, q, r) = mesh.triangle(t)
                let cross = (q - p).cross(r - p)
                guard cross.length > 1e-12 else { continue }
                let k = Int32(corners.count)
                corners.append((p, q, r))
                normals.append(cross.normalized)
                let i0 = index(Vec3(min(p.x, q.x, r.x) - tolerance, min(p.y, q.y, r.y) - tolerance, min(p.z, q.z, r.z) - tolerance))
                let i1 = index(Vec3(max(p.x, q.x, r.x) + tolerance, max(p.y, q.y, r.y) + tolerance, max(p.z, q.z, r.z) + tolerance))
                for x in i0.x...i1.x { for y in i0.y...i1.y { for z in i0.z...i1.z { cells[key(x, y, z), default: []].append(k) } } }
            }
        }

        func index(_ p: Vec3) -> (x: Int, y: Int, z: Int) {
            (min(max(Int(((p.x - lo.x) / cell).rounded(.down)), 0), n.x - 1),
             min(max(Int(((p.y - lo.y) / cell).rounded(.down)), 0), n.y - 1),
             min(max(Int(((p.z - lo.z) / cell).rounded(.down)), 0), n.z - 1))
        }

        func key(_ x: Int, _ y: Int, _ z: Int) -> Int { (x * n.y + y) * n.z + z }

        /// A facet within `tolerance` of the point, facing as `normal` does (within about 25°).
        func covers(_ p: Vec3, normal: Vec3, tolerance: Double) -> Bool {
            let i = index(p)
            guard let list = cells[key(i.x, i.y, i.z)] else { return false }
            for k in list where normals[Int(k)].dot(normal) > 0.9 {
                let t = corners[Int(k)]
                if (MeshDeviation.closest(p, t.0, t.1, t.2) - p).length <= tolerance { return true }
            }
            return false
        }
    }

    private static func oneWay(_ source: Mesh, onto target: Mesh, tolerance: Double, into result: inout Result) {
        let grid = Grid(target, tolerance: tolerance)
        for t in 0..<source.triangleCount {
            let (p, q, r) = source.triangle(t)
            let cross = (q - p).cross(r - p)
            let area = cross.length / 2
            guard area > 1e-9 else { continue }
            result.total += area
            let middle = (p + q + r) * (1.0 / 3)
            if grid.covers(middle, normal: cross.normalized, tolerance: tolerance) { continue }
            result.missed += area
            if area > result.worstArea { result.worstArea = area; result.worst = middle }
        }
    }

    /// The triangle's point nearest to `p`.
    static func closest(_ p: Vec3, _ a: Vec3, _ b: Vec3, _ c: Vec3) -> Vec3 {
        let ab = b - a, ac = c - a, ap = p - a
        let d1 = ab.dot(ap), d2 = ac.dot(ap)
        if d1 <= 0, d2 <= 0 { return a }
        let bp = p - b
        let d3 = ab.dot(bp), d4 = ac.dot(bp)
        if d3 >= 0, d4 <= d3 { return b }
        let vc = d1 * d4 - d3 * d2
        if vc <= 0, d1 >= 0, d3 <= 0 { return a + ab * (d1 / (d1 - d3)) }
        let cp = p - c
        let d5 = ab.dot(cp), d6 = ac.dot(cp)
        if d6 >= 0, d5 <= d6 { return c }
        let vb = d5 * d2 - d1 * d6
        if vb <= 0, d2 >= 0, d6 <= 0 { return a + ac * (d2 / (d2 - d6)) }
        let va = d3 * d6 - d5 * d4
        if va <= 0, d4 - d3 >= 0, d5 - d6 >= 0 { return b + (c - b) * ((d4 - d3) / ((d4 - d3) + (d5 - d6))) }
        let denom = 1 / (va + vb + vc)
        return a + ab * (vb * denom) + ac * (vc * denom)
    }
}
