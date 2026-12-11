import Foundation

/// Rebuilds a Fusion 360 design as an editable CAD Takeoff history: user parameters, sketches
/// with their constraints and dimensions (expressions kept), extrusions and revolutions linked to
/// the sketches, fillets, chamfers, holes and shells. Every rebuilt body is checked against the
/// one Fusion made (volume and size): a body that does not match — made with a feature not
/// converted yet — comes in as its mesh instead, so nothing is ever lost or wrong.
public enum FusionImport {
    public struct Report: Sendable, Equatable {
        /// Bodies rebuilt from the history (editable), and those brought in as meshes.
        public var editable: [String] = []
        public var meshes: [String] = []
        /// Features not converted (name: reason).
        public var skipped: [String] = []
        /// Converted, but not quite as in Fusion (a measured length instead of its rule…).
        public var notes: [String] = []
        /// Why each body that came in as a mesh could not be rebuilt (body name: reasons).
        public var causes: [String: [String]] = [:]
        /// What the add-in could not read in Fusion.
        public var unread: [String] = []

        public var summary: String {
            var s = "Da Fusion: \(editable.count) corp\(editable.count == 1 ? "o" : "i") modificabil\(editable.count == 1 ? "e" : "i")"
            if !meshes.isEmpty { s += ", \(meshes.count) come mesh (" + meshes.joined(separator: ", ") + ")" }
            if !skipped.isEmpty { s += " · non convertiti: " + skipped.prefix(4).joined(separator: "; ") + (skipped.count > 4 ? "…" : "") }
            if !notes.isEmpty { s += " · da sapere: " + notes.prefix(3).joined(separator: "; ") + (notes.count > 3 ? "…" : "") }
            return s
        }

        /// Everything, one line each (the «Rapporto import» sheet; `summary` is the status line).
        public var details: String {
            var lines = ["Da Fusion: \(editable.count) modificabil\(editable.count == 1 ? "e" : "i"), \(meshes.count) come mesh"]
            if !editable.isEmpty { lines += ["", "MODIFICABILI"] + editable.map { "  " + $0 } }
            if !meshes.isEmpty {
                lines += ["", "COME MESH"]
                for m in meshes {
                    lines.append("  " + m)
                    lines += (causes[m] ?? ["nessuna feature convertita produce questo corpo"]).map { "      " + $0 }
                }
            }
            if !skipped.isEmpty { lines += ["", "FEATURE NON CONVERTITE"] + skipped.map { "  " + $0 } }
            if !notes.isEmpty { lines += ["", "CONVERTITE CON DIFFERENZE"] + notes.map { "  " + $0 } }
            if !unread.isEmpty { lines += ["", "NON LETTE IN FUSION"] + unread.map { "  " + $0 } }
            return lines.joined(separator: "\n")
        }
    }

    /// `meshes`: the .ftk's imported-mesh steps (the bodies as Fusion made them), by index.
    public static func convert(_ t: FusionTimeline, meshes: [Feature]) -> (CADDocument, Report) {
        var report = Report()
        report.unread = t.notes ?? []
        var doc = CADDocument()
        // The features not converted, by the bodies Fusion says they made or changed.
        var blame: [(body: String, reason: String)] = []

        // Parameters: user ones with their expressions (units dropped: mm and degrees).
        let byName = Dictionary(t.parameters.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let users = t.parameters.filter(\.isUser)
        var values: [String: Double] = [:]
        for p in users where Formula.isValidName(p.name) { values[p.name] = p.value }
        func expression(_ text: String?, _ value: Double) -> String? {
            guard let text else { return nil }
            return translate(text, value: value, parameters: byName, users: values)
        }
        doc.parameters = users.filter { Formula.isValidName($0.name) }.map { p in
            UserParameter(name: p.name, expression: translate(p.expression, value: p.value, parameters: byName, users: values, keepPlain: true)
                          ?? number(p.value), comment: p.comment ?? "")
        }
        if (try? CADDocument.values(of: doc.parameters)) == nil {
            doc.parameters = users.filter { Formula.isValidName($0.name) }.map { UserParameter(name: $0.name, expression: number($0.value), comment: $0.comment ?? "") }
        }

        // Sketches.
        var sketches: [String: BuiltSketch] = [:]
        for fs in t.sketches { sketches[fs.id] = build(fs, expression: expression) }
        var placed = Set<String>()
        func useSketch(_ id: String) {
            guard !placed.contains(id), let s = sketches[id] else { return }
            placed.insert(id)
            doc.timeline.append(TimelineItem(.sketch(s.sketch)))
        }

        // Features, in history order (and what each made, for repeated components).
        var madeBy: [String: [UUID]] = [:]
        for f in t.features {
            let before = Set(doc.features.map(\.id))
            defer {
                if let c = f.component { madeBy[c, default: []] += doc.features.map(\.id).filter { !before.contains($0) } }
            }
            do {
                switch f.type {
                case "extrude", "revolve":
                    let (sid, sketchID, added) = try profileFeatures(f, sketches: sketches, expression: expression, notes: &report.notes)
                    useSketch(sid)
                    for (feature, seeds) in added {
                        doc.timeline.append(TimelineItem(.feature(feature)))
                        doc.sketchLinks.append(SketchLink(featureID: feature.id, sketchID: sketchID, shapeID: UUID(), seeds: seeds))
                    }
                case "fillet", "chamfer": try addEdgeFeature(f, doc: &doc, expression: expression)
                case "hole": try addHole(f, doc: &doc, expression: expression)
                case "pattern", "mirror": try addCopies(f, doc: &doc, notes: &report.notes)
                case "shell": try addShell(f, doc: &doc)
                case "combine": try addCombine(f, doc: &doc)
                default: throw Skip("tipo \(f.type) non ancora convertito")
                }
            } catch let skip as Skip {
                report.skipped.append("\(f.name): \(skip.reason)")
                for body in f.bodies ?? [] { blame.append((body: body, reason: "\(f.name): \(skip.reason)")) }
            } catch {
                report.skipped.append("\(f.name): \(error.localizedDescription)")
                for body in f.bodies ?? [] { blame.append((body: body, reason: "\(f.name): \(error.localizedDescription)")) }
            }
        }
        for s in t.sketches { useSketch(s.id) }   // sketches no feature used, at the end

        // A component placed several times: its bodies (rebuilt at the first placement) copied
        // to every other placement, each copy a body of its own as in Fusion.
        let components = (t.components ?? []).filter { !$0.copies.isEmpty }
        if !components.isEmpty {
            let built = DesignEvaluator.evaluate(doc, revision: "fusion-components").bodies
            for c in components {
                let mine = Set(madeBy[c.id] ?? [])
                let sources = built.filter { mine.contains($0.id) }.map(\.id)
                guard !sources.isEmpty else { continue }
                var placed = 0
                for (k, t) in c.copies.enumerated() where t.count == 3 && t.allSatisfy({ $0.count == 4 }) {
                    for source in sources {
                        let colour = doc.features.first { $0.id == source }?.color ?? .defaultColor
                        let spec = PatternSpec(body: source, kind: .rectangular, placements: [t.flatMap { $0 }])
                        doc.timeline.append(TimelineItem(.feature(Feature(name: "\(c.name):\(k + 2)", kind: .pattern(spec), color: colour))))
                        placed += 1
                    }
                }
                report.notes.append("\(c.name): \(c.copies.count + 1) volte nell'assieme, ricostruito una volta e copiato (\(placed) copie)")
            }
        }

        // Check every body against Fusion's; the ones that differ come in as meshes.
        let built = DesignEvaluator.evaluate(doc, revision: "fusion").bodies
        var matched = Set<UUID>(), replaced = Set<Int>()
        var differs: [String: String] = [:]
        for body in t.bodies {
            // Same volume and extent, and where Fusion's mesh came along the same shape: facet by
            // facet, so a small feature that did not come in is not passed off as rebuilt.
            let reference: Mesh? = body.mesh.flatMap { m -> Mesh? in meshes.indices.contains(m) ? meshes[m].buildMesh() : nil }
            let candidate = built.first { b in
                guard !matched.contains(b.id), same(body, b.mesh) else { return false }
                guard let reference, !reference.isEmpty else { return true }
                let d = MeshDeviation.compare(b.mesh, reference, tolerance: MeshDeviation.tolerance(for: reference))
                if d.matches { return true }
                let at = d.worst.map { String(format: " vicino a (%.1f, %.1f, %.1f)", $0.x, $0.y, $0.z) } ?? ""
                differs[body.name] = String(format: "ricostruito con volume e ingombro giusti, ma la forma non è quella di Fusion: %.1f mm² di superficie diversa", d.missed) + at
                return false
            }
            guard let b = candidate else { continue }
            matched.insert(b.id)
            if let i = doc.features.firstIndex(where: { $0.id == b.id }) {
                doc.features[i].name = body.name
                if let m = body.mesh, meshes.indices.contains(m) { doc.features[i].color = meshes[m].color }
            }
            if let m = body.mesh { replaced.insert(m) }
            report.editable.append(body.name)
        }
        // Every mesh stays but those a checked, rebuilt body replaces (one Fusion could not
        // measure is kept too).
        let fallbacks = meshes.indices.filter { !replaced.contains($0) }.map { meshes[$0] }
        report.meshes = fallbacks.map(\.name)
        // Why each one stayed a mesh: the features on it that were not converted (the first is
        // usually the cause of the others), or a shape that came out different.
        for name in report.meshes {
            var reasons = blame.filter { name == $0.body || name.hasSuffix(" · " + $0.body) }.map(\.reason)
            if let d = differs[name] { reasons.append(d) }
            if !reasons.isEmpty { report.causes[name] = reasons }
        }
        // Rebuilt bodies that match nothing are kept, hidden, to be looked at.
        for b in built where !matched.contains(b.id) {
            if let i = doc.features.firstIndex(where: { $0.id == b.id }) {
                doc.features[i].isVisible = false
                doc.features[i].name = "⚠︎ " + doc.features[i].name + " (diverso da Fusion)"
            }
        }
        for m in fallbacks { doc.timeline.append(TimelineItem(.feature(m))) }
        return (doc, report)
    }

    struct Skip: Error { let reason: String; init(_ r: String) { reason = r } }

    // MARK: Expressions

    /// A Fusion expression in CAD Takeoff's terms: units dropped or turned into factors, model
    /// parameters (d1…) replaced by their own expressions; nil unless it still gives `value` and
    /// names a user parameter (`keepPlain`: also plain numbers).
    static func translate(_ text: String, value: Double, parameters: [String: FusionTimeline.Parameter], users: [String: Double],
                          keepPlain: Bool = false, depth: Int = 0) -> String? {
        guard depth < 8 else { return nil }
        let factors: [String: String] = ["mm": "", "cm": "* 10", "m": "* 1000", "in": "* 25.4", "ft": "* 304.8", "deg": "", "rad": "* 180 / pi"]
        let functions: Set<String> = ["sqrt", "min", "max", "round", "pi", "sin", "cos", "tan", "abs", "floor", "ceil"]
        var out = "", i = text.startIndex
        while i < text.endIndex {
            let ch = text[i]
            if ch.isLetter || ch == "_" {
                var j = i
                while j < text.endIndex, text[j].isLetter || text[j].isNumber || text[j] == "_" { j = text.index(after: j) }
                let word = String(text[i..<j])
                if let f = factors[word] { out += f.isEmpty ? "" : " " + f }
                else if users[word] != nil || functions.contains(word) { out += word }
                else if let p = parameters[word] {
                    guard let inner = translate(p.expression, value: p.value, parameters: parameters, users: users, keepPlain: true, depth: depth + 1)
                    else { out += "(" + number(p.value) + ")"; i = j; continue }
                    out += "(" + inner + ")"
                } else { return nil }
                i = j
            } else {
                out.append(ch); i = text.index(after: i)
            }
        }
        let clean = out.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        guard let v = try? Formula.evaluate(clean, users), abs(v - value) <= 1e-6 * max(1, abs(value)) else { return nil }
        if !keepPlain, Formula.names(in: clean).allSatisfy({ !users.keys.contains($0) }) { return nil }
        return clean
    }

    static func number(_ v: Double) -> String {
        var s = String(format: "%.6f", v)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }

    // MARK: Sketches

    struct BuiltSketch {
        var sketch: Sketch
        var curves: [String: (id: UUID, type: String)]
        var points: [String: SketchRef]
        var profiles: [String: Vec2]
    }

    static func v3(_ a: [Double]) -> Vec3 { a.count >= 3 ? Vec3(a[0], a[1], a[2]) : .zero }
    static func v2(_ a: [Double]) -> Vec2 { a.count >= 2 ? Vec2(a[0], a[1]) : Vec2(0, 0) }

    static func build(_ fs: FusionTimeline.Sketch, expression: (String?, Double) -> String?) -> BuiltSketch {
        let plane = SketchPlane(origin: v3(fs.origin), xAxis: v3(fs.xAxis).normalized, yAxis: v3(fs.yAxis).normalized)
        let at = Dictionary(fs.points.map { ($0.id, Vec2($0.x, $0.y)) }, uniquingKeysWith: { a, _ in a })
        var shapes: [SketchShape] = []
        var roles: [String: [SketchRef]] = [:]
        var curves: [String: (id: UUID, type: String)] = [:]
        for c in fs.curves {
            let id = UUID()
            var kind: SketchShape.Kind?
            switch c.type {
            case "line":
                if let s = c.start, let e = c.end, let a = at[s], let b = at[e] {
                    kind = .polyline([a, b], closed: false)
                    roles[s, default: []].append(.point(id, 0)); roles[e, default: []].append(.point(id, 1))
                }
            case "circle":
                if let cc = c.center, let o = at[cc], let r = c.radius, r > 0 {
                    kind = .circle(center: o, radius: r)
                    roles[cc, default: []].append(.point(id, 0))
                }
            case "arc":
                if let cc = c.center, let s = c.start, let e = c.end, let o = at[cc], let a = at[s], let b = at[e] {
                    let r = c.radius ?? (a - o).length
                    kind = .arc(center: o, radius: r, start: atan2(a.y - o.y, a.x - o.x), end: atan2(b.y - o.y, b.x - o.x))
                    roles[cc, default: []].append(.point(id, 0)); roles[s, default: []].append(.point(id, 1)); roles[e, default: []].append(.point(id, 2))
                }
            case "spline":
                let ids = c.points ?? []
                let pts = ids.compactMap { at[$0] }
                if pts.count >= 2, pts.count == ids.count {
                    kind = .spline(points: pts, closed: c.closed ?? false)
                    for (k, p) in ids.enumerated() { roles[p, default: []].append(.point(id, k)) }
                }
            default:
                if let pl = c.polyline, pl.count >= 2 { kind = .polyline(pl.map(v2), closed: c.closed ?? false) }
            }
            guard let kind else { continue }
            shapes.append(SketchShape(id: id, kind: kind, isConstruction: c.construction ?? false))
            curves[c.id] = (id, c.type)
        }
        var sketch = Sketch(name: fs.name, plane: plane, shapes: shapes)
        let points = roles.compactMapValues(\.first)

        func curveRef(_ key: String?) -> SketchRef? {
            guard let key, let c = curves[key] else { return nil }
            switch c.type {
            case "line": return .segment(c.id, 0)
            case "circle", "arc": return .circle(c.id, 0)
            default: return nil
            }
        }
        func pointRef(_ key: String?) -> SketchRef? { key.flatMap { points[$0] } }
        func isLine(_ key: String?) -> Bool { key.flatMap { curves[$0]?.type } == "line" }
        func isRound(_ key: String?) -> Bool { ["circle", "arc"].contains(key.flatMap { curves[$0]?.type } ?? "") }

        var wanted: [SketchConstraint] = []
        // Curves sharing a point in Fusion: coincident here (each shape owns its points).
        for list in roles.values where list.count > 1 {
            for r in list.dropFirst() { wanted.append(SketchConstraint(.coincident(list[0], r))) }
        }
        for c in fs.constraints ?? [] {
            var kind: SketchConstraintKind?
            switch c.type {
            case "horizontal": kind = curveRef(c.a).map { .horizontal($0) }
            case "vertical": kind = curveRef(c.a).map { .vertical($0) }
            case "coincident":
                if let p = pointRef(c.a) {
                    if let q = pointRef(c.b) { kind = .coincident(p, q) }
                    else if isLine(c.b), let l = curveRef(c.b) { kind = .pointOnLine(p, l) }
                    else if isRound(c.b), let k = curveRef(c.b) { kind = .pointOnCircle(p, k) }
                }
            case "parallel": if let a = curveRef(c.a), let b = curveRef(c.b) { kind = .parallel(a, b) }
            case "perpendicular": if let a = curveRef(c.a), let b = curveRef(c.b) { kind = .perpendicular(a, b) }
            case "tangent": if let a = curveRef(c.a), let b = curveRef(c.b) { kind = .tangent(a, b) }
            case "equal": if let a = curveRef(c.a), let b = curveRef(c.b) { kind = .equal(a, b) }
            case "concentric": if let a = curveRef(c.a), let b = curveRef(c.b) { kind = .concentric(a, b) }
            case "midpoint": if let p = pointRef(c.a), isLine(c.b), let l = curveRef(c.b) { kind = .midpoint(p, l) }
            case "symmetry": if let p = pointRef(c.a), let q = pointRef(c.b), isLine(c.c), let l = curveRef(c.c) { kind = .symmetric(p, q, l) }
            default: break
            }
            if let kind { wanted.append(SketchConstraint(kind)) }
        }
        for p in fs.points where p.fixed == true {
            if let r = pointRef(p.id) { wanted.append(SketchConstraint(.fix(r, Vec2(p.x, p.y)))) }
        }
        for d in fs.dimensions ?? [] {
            var kind: SketchConstraintKind?
            switch d.type {
            case "distance":
                if let p = pointRef(d.a), let q = pointRef(d.b) { kind = .distance(p, q, d.value) }
                else if let p = pointRef(d.a) ?? pointRef(d.b), let l = isLine(d.a) ? curveRef(d.a) : (isLine(d.b) ? curveRef(d.b) : nil) { kind = .distance(p, l, d.value) }
                else if d.b == nil, isLine(d.a), let l = curveRef(d.a) { kind = .length(l, d.value) }
                else if isLine(d.a), isLine(d.b), let l = curveRef(d.a), let m = curveRef(d.b) { kind = .distance(l, m, d.value) }
            case "horizontal", "vertical":
                var p = pointRef(d.a), q = pointRef(d.b)
                if d.b == nil, isLine(d.a), let c = curves[d.a] { p = .point(c.id, 0); q = .point(c.id, 1) }
                if let p, let q { kind = d.type == "horizontal" ? .horizontalDistance(p, q, d.value) : .verticalDistance(p, q, d.value) }
            case "diameter": kind = curveRef(d.a).map { .diameter($0, d.value) }
            case "radius": kind = curveRef(d.a).map { .radius($0, d.value) }
            case "angle": if let a = curveRef(d.a), let b = curveRef(d.b) { kind = .angle(a, b, d.value) }
            default: break
            }
            if let kind { wanted.append(SketchConstraint(kind, expression: expression(d.expression, d.value))) }
        }
        // Only what the drawing as Fusion solved it already satisfies (an angle measured the other
        // way round, a dimension this solver reads differently, is left out rather than bending it).
        let reference = sketch.shapes
        var all = sketch
        all.constraints = wanted
        if all.solve(), close(all.shapes, reference) {
            sketch.constraints = wanted
        } else {
            for c in wanted {
                var trial = sketch
                trial.constraints.append(c)
                if trial.solve(), close(trial.shapes, reference) { sketch.constraints.append(c) }
            }
        }
        sketch.shapes = reference

        // Profiles: the face of the arrangement with the same area and extent.
        var profiles: [String: Vec2] = [:]
        let faces = sketch.faces
        for p in fs.profiles ?? [] {
            let lo = v2(p.min), hi = v2(p.max), size = max((hi - lo).length, 1)
            let face = faces.first { f in
                let xs = f.outline.map(\.x), ys = f.outline.map(\.y)
                guard let fx0 = xs.min(), let fx1 = xs.max(), let fy0 = ys.min(), let fy1 = ys.max() else { return false }
                let tol = 2e-3 * size + 1e-2
                return abs(f.area - p.area) <= 2e-3 * p.area + 1e-2
                    && abs(fx0 - lo.x) < tol && abs(fx1 - hi.x) < tol && abs(fy0 - lo.y) < tol && abs(fy1 - hi.y) < tol
            }
            if let face { profiles[p.id] = face.seed }
        }
        return BuiltSketch(sketch: sketch, curves: curves, points: points, profiles: profiles)
    }

    static func close(_ a: [SketchShape], _ b: [SketchShape]) -> Bool {
        guard a.count == b.count else { return false }
        for (s, t) in zip(a, b) {
            for i in 0..<max(s.pointCount, 1) {
                guard let p = s.point(i), let q = t.point(i) else { continue }
                if (p - q).length > 1e-4 { return false }
            }
            if let c = s.circle(0), let d = t.circle(0), abs(c.radius - d.radius) > 1e-4 { return false }
        }
        return true
    }

    // MARK: Features

    static func operation(_ text: String?) throws -> BooleanOperation {
        switch text ?? "newBody" {
        case "newBody": return .newBody
        case "join": return .join
        case "cut": return .cut
        case "intersect": return .intersect
        default: throw Skip("operazione \(text ?? "") non supportata")
        }
    }

    /// An extrusion or revolution: one solid per area (disjoint areas are separate bodies), each
    /// with the points that find its area again when the sketch changes.
    static func profileFeatures(_ f: FusionTimeline.Feature, sketches: [String: BuiltSketch],
                                expression: (String?, Double) -> String?, notes: inout [String]) throws -> (String, UUID, [(Feature, [Vec2])]) {
        let keys = f.profiles ?? []
        let sketchIDs = Set(keys.map { String($0.split(separator: "/").first ?? "") })
        guard sketchIDs.count == 1, let sid = sketchIDs.first, let built = sketches[sid] else { throw Skip("profili da più schizzi o mancanti") }
        let seeds = keys.compactMap { built.profiles[String($0.split(separator: "/").dropFirst().joined(separator: "/"))] }
        guard seeds.count == keys.count, !seeds.isEmpty else { throw Skip("profilo non ritrovato nello schizzo") }
        let op = try operation(f.operation)
        let sketch = built.sketch
        let areas = sketch.areas(seeds: seeds)
        guard !areas.isEmpty else { throw Skip("profilo non chiuso") }
        var added: [(Feature, [Vec2])] = []
        for area in areas {
            let own = seeds.filter { area.contains($0) }
            var feature: Feature
            if f.type == "extrude" {
                guard let e = f.extent else { throw Skip("estensione mancante") }
                var height = abs(e.distance ?? 10)
                var reversed = (e.reversed ?? false) != ((e.distance ?? 0) < 0)
                var symmetric = false, through = false
                var plane = sketch.plane
                var heightExpression = e.expression
                // Where it really is along the normal, as Fusion measured it: from there, a start
                // away from the sketch, two sides, «to an object» come in as the same solid.
                let measured: (lo: Double, hi: Double)? = {
                    guard let s = e.measuredStart, let t = e.measuredEnd, abs(t - s) > 1e-6 else { return nil }
                    return (min(s, t), max(s, t))
                }()
                func fromMeasure(_ why: String) throws {
                    guard let m = measured else { throw Skip(why) }
                    guard (e.taper ?? 0) == 0 else { throw Skip("sformo con \(why)") }
                    height = m.hi - m.lo; reversed = false
                    plane.origin = sketch.plane.origin + sketch.plane.normal * m.lo
                }
                switch e.type {
                case "distance":
                    if e.start != nil || e.startType != nil {
                        try fromMeasure("inizio spostato")
                        if let d = e.distance, abs(abs(d) - height) > 1e-6 { heightExpression = nil }
                    }
                case "symmetric": symmetric = true
                case "through": through = true; height = 10; reversed = e.reversed ?? false
                case "twoSides":
                    try fromMeasure("estrusione a due lati")
                    if let d1 = e.distance, let d2 = e.distance2, abs(abs(d1) + abs(d2) - height) < 1e-6, let x1 = e.expression, let x2 = e.expression2 {
                        heightExpression = "(\(x1)) + (\(x2))"
                    } else { heightExpression = nil }
                default:
                    // To a face or object: the measured length (not parametric: it follows nothing here).
                    try fromMeasure("estensione «\(e.type)»")
                    heightExpression = nil
                    notes.append("\(f.name): estensione «\(e.type)» convertita con la misura di Fusion (\(number(height)) mm), non parametrica")
                }
                guard height > 1e-6 else { throw Skip("altezza nulla") }
                let onXY = plane.isXY && !reversed
                feature = Feature(name: f.name, kind: .extrude(profile: Profile2D(points: area.outline), height: height), operation: op,
                                  placement: onXY ? nil : FeaturePlacement(plane: plane, reversed: reversed),
                                  holes: area.holes.map { Profile2D(points: $0) })
                feature.keyProfile(from: sketch)
                feature.symmetric = symmetric
                feature.throughAll = through
                feature.taper = e.taper ?? 0
                if !through, let x = expression(heightExpression, height) { feature.expressions["height"] = x }
            } else {
                guard let axis = f.axis else { throw Skip("asse mancante") }
                var start: Vec2, end: Vec2, ref: SketchRef?
                if let key = axis.curve, let c = built.curves[key], c.type == "line",
                   let seg = sketch.shapes.first(where: { $0.id == c.id })?.segment(0) {
                    (start, end, ref) = (seg.0, seg.1, .segment(c.id, 0))
                } else if let o = axis.origin, let d = axis.direction {
                    let p0 = v3(o), p1 = v3(o) + v3(d).normalized * 10
                    let n = sketch.plane.normal
                    guard abs((p0 - sketch.plane.origin).dot(n)) < 1e-4, abs(v3(d).normalized.dot(n)) < 1e-6 else { throw Skip("asse fuori dal piano dello schizzo") }
                    (start, end, ref) = (sketch.plane.local(p0), sketch.plane.local(p1), nil)
                } else { throw Skip("asse non riconosciuto") }
                let spec = RevolveSpec(profile: Profile2D(points: area.outline), plane: sketch.plane, axisStart: start, axisEnd: end, axisRef: ref,
                                       angle: min(abs(f.angle ?? 360), 360), reversed: (f.angle ?? 360) < 0)
                feature = Feature(name: f.name, kind: .revolve(spec), operation: op, holes: area.holes.map { Profile2D(points: $0) })
            }
            added.append((feature, own.isEmpty ? [area.seed] : own))
        }
        return (sid, sketch.id, added)
    }

    /// Fillets and chamfers: each edge found again on the bodies built so far, by its points.
    static func addEdgeFeature(_ f: FusionTimeline.Feature, doc: inout CADDocument, expression: (String?, Double) -> String?) throws {
        guard let size = f.size, size > 0, let edges = f.edges, !edges.isEmpty else { throw Skip("spigoli o misura mancanti") }
        let bodies = DesignEvaluator.evaluate(doc, revision: "fusion-edges").bodies
        var refs: [EdgeRef] = []
        for samples in edges {
            let pts = samples.map(v3)
            guard let mid = pts.dropFirst(pts.count / 2).first else { continue }
            let found = bodies.lazy.flatMap(\.snapshot.edges).first { e in
                e.faces.count == 2 && pts.allSatisfy { p in distance(p, to: e.polyline) < 0.02 }
            }
            guard let e = found else { throw Skip("spigolo non ritrovato") }
            refs.append(EdgeRef(faces: e.faces, point: closest(mid, on: e.polyline)))
        }
        let spec = ChamferSpec(edges: refs, profile: f.type == "fillet" ? .round : .flat, distance: size)
        var feature = Feature(name: f.name, kind: .chamfer(spec))
        // The radius or distance keeps following its parameter, as the extrusion's height does.
        if let x = expression(f.sizeExpression, size) { feature.expressions["distance"] = x }
        doc.timeline.append(TimelineItem(.feature(feature)))
    }

    /// A hole feature: simple, counterbored or countersunk, its sizes as Fusion gives them; the
    /// holes that go the same way to the same depth are one feature (one per group otherwise).
    static func addHole(_ f: FusionTimeline.Feature, doc: inout CADDocument, expression: (String?, Double) -> String?) throws {
        guard let centers = f.centers, !centers.isEmpty, let d = f.diameter, d > 0 else { throw Skip("foro senza posizione o diametro") }
        let style: HoleSpec.Style = switch f.style { case "counterbore": .counterbore; case "countersink": .countersink; default: .simple }
        if style != .simple, (f.headDiameter ?? 0) <= d { throw Skip("foro \(style.label.lowercased()) senza diametro della testa") }
        let dirs = (f.directions?.count == centers.count ? f.directions! : Array(repeating: f.direction ?? [0, 0, -1], count: centers.count)).map { v3($0).normalized }
        let depths: [Double?] = f.depths?.count == centers.count ? f.depths! : Array(repeating: f.depth, count: centers.count)
        // Holes drilled the same way to the same depth together.
        var groups: [(dir: Vec3, depth: Double?, centers: [Vec3])] = []
        for (k, c) in centers.enumerated() {
            if let g = groups.firstIndex(where: { ($0.dir - dirs[k]).length < 1e-6 && $0.depth == depths[k] }) { groups[g].centers.append(v3(c)) }
            else { groups.append((dirs[k], depths[k], [v3(c)])) }
        }
        for (k, g) in groups.enumerated() {
            var spec = HoleSpec(centers: g.centers, direction: g.dir, style: style, fit: .manual, size: nil, diameter: d, depth: g.depth)
            if style != .simple { spec.headDiameter = f.headDiameter ?? 0 }
            if style == .counterbore { spec.counterboreDepth = f.counterboreDepth ?? 0 }
            if style == .countersink, let a = f.countersinkAngle { spec.countersinkAngle = a }
            var feature = Feature(name: groups.count == 1 ? f.name : "\(f.name) (\(k + 1))", kind: .hole(spec))
            if let x = expression(f.diameterExpression, d) { feature.expressions["diameter"] = x }
            doc.timeline.append(TimelineItem(.feature(feature)))
        }
    }

    /// A pattern or mirror of features: every copy of the features it names, placed where Fusion
    /// put it — holes with their centres moved, extrusions and revolves on their plane moved (and
    /// still following their sketch). Count and spacing are not editable here: said in the report.
    static func addCopies(_ f: FusionTimeline.Feature, doc: inout CADDocument, notes: inout [String]) throws {
        if f.inputKind == "BRepBody" { return try addBodyCopies(f, doc: &doc, notes: &notes) }
        if let other = f.inputKind { throw Skip("serie di \(other) non ancora convertita") }
        guard let names = f.inputs, !names.isEmpty, let transforms = f.transforms, !transforms.isEmpty else { throw Skip("serie senza elementi") }
        let sources = doc.features.filter { names.contains($0.name) }
        guard !sources.isEmpty else { throw Skip("le feature ripetute non sono state convertite") }
        var copies = 0
        for (k, t) in transforms.enumerated() {
            guard t.count == 3, t.allSatisfy({ $0.count == 4 }) else { throw Skip("posizione della copia non valida") }
            let r = [Vec3(t[0][0], t[1][0], t[2][0]), Vec3(t[0][1], t[1][1], t[2][1]), Vec3(t[0][2], t[1][2], t[2][2])]   // columns
            let shift = Vec3(t[0][3], t[1][3], t[2][3])
            func dir(_ v: Vec3) -> Vec3 { r[0] * v.x + r[1] * v.y + r[2] * v.z }
            func point(_ p: Vec3) -> Vec3 { dir(p) + shift }
            let mirrored = r[0].cross(r[1]).dot(r[2]) < 0
            for source in sources {
                var copy = source
                copy.id = UUID()
                copy.name = "\(source.name) (copia \(k + 1))"
                switch source.kind {
                case var .hole(spec):
                    spec.centers = spec.centers.map(point)
                    spec.direction = dir(spec.direction).normalized
                    copy.kind = .hole(spec)
                case .extrude:
                    let placement = source.placement ?? FeaturePlacement(plane: .xy)
                    var plane = placement.plane
                    plane.origin = point(plane.origin + source.position)
                    plane.xAxis = dir(plane.xAxis); plane.yAxis = dir(plane.yAxis)
                    copy.position = .zero
                    // A mirror turns the plane over: the extrusion then goes the other way along it.
                    copy.placement = FeaturePlacement(plane: plane, reversed: placement.reversed != mirrored)
                case var .revolve(spec):
                    spec.plane.origin = point(spec.plane.origin + source.position)
                    spec.plane.xAxis = dir(spec.plane.xAxis); spec.plane.yAxis = dir(spec.plane.yAxis)
                    if mirrored { spec.reversed.toggle() }
                    copy.position = .zero
                    copy.kind = .revolve(spec)
                default:
                    throw Skip("copie di «\(source.name)» non ancora convertite")
                }
                doc.timeline.append(TimelineItem(.feature(copy)))
                // The copy follows the same sketch as its original.
                for link in doc.sketchLinks where link.featureID == source.id {
                    var l = link
                    l.featureID = copy.id
                    doc.sketchLinks.append(l)
                }
                copies += 1
            }
        }
        notes.append("\(f.name): \(copies) copie al loro posto (numero e passo non modificabili qui)")
    }

    static func addShell(_ f: FusionTimeline.Feature, doc: inout CADDocument) throws {
        guard let t = f.size, t > 0 else { throw Skip("spessore mancante") }
        let bodies = DesignEvaluator.evaluate(doc, revision: "fusion-shell").bodies
        var body: UUID?
        var open: [FaceID] = []
        for pair in f.faces ?? [] {
            guard pair.count == 2 else { continue }
            let p = v3(pair[0]), n = v3(pair[1]).normalized
            var hit: (UUID, FaceID)?
            for b in bodies {
                for face in b.snapshot.faces {
                    guard let (o, m) = b.snapshot.flatPlane(of: face.id), m.dot(n) > 0.999, abs((p - o).dot(m)) < 0.01 else { continue }
                    if b.snapshot.contains(p, onFace: face.id) { hit = (b.id, face.id); break }
                }
                if hit != nil { break }
            }
            guard let (bid, fid) = hit, body == nil || body == bid else { throw Skip("faccia aperta non ritrovata") }
            body = bid; open.append(fid)
        }
        guard let target = body ?? bodies.last?.id else { throw Skip("corpo da svuotare non trovato") }
        doc.timeline.append(TimelineItem(.feature(Feature(name: f.name, kind: .shell(ShellSpec(body: target, thickness: t, openFaces: open))))))
    }

    /// A pattern or mirror of bodies: the bodies found among the rebuilt ones (volume and extent
    /// just before it); each copy a body of its own at Fusion's place, as Fusion makes them.
    static func addBodyCopies(_ f: FusionTimeline.Feature, doc: inout CADDocument, notes: inout [String]) throws {
        guard let inputs = f.inputBodies, !inputs.isEmpty, let transforms = f.transforms, !transforms.isEmpty else { throw Skip("serie di corpi senza elementi") }
        let built = DesignEvaluator.evaluate(doc, revision: "fusion-body-pattern").bodies
        var used = Set<UUID>(), sources: [UUID] = []
        for b in inputs {
            guard let hit = built.first(where: { !used.contains($0.id) && same(b, $0.mesh) }) else { throw Skip("corpo «\(b.name)» da ripetere non ritrovato") }
            used.insert(hit.id); sources.append(hit.id)
        }
        var copies = 0
        for (k, t) in transforms.enumerated() {
            guard t.count == 3, t.allSatisfy({ $0.count == 4 }) else { throw Skip("posizione della copia non valida") }
            for source in sources {
                let spec = PatternSpec(body: source, kind: .rectangular, placements: [t.flatMap { $0 }])
                let colour = doc.features.first { $0.id == source }?.color ?? .defaultColor
                doc.timeline.append(TimelineItem(.feature(Feature(name: "\(f.name) (copia \(k + 1))", kind: .pattern(spec), color: colour))))
                copies += 1
            }
        }
        notes.append("\(f.name): \(copies) copie di corpi al loro posto")
    }

    /// Combina: the target and tool bodies found among the ones rebuilt so far by their volume
    /// and extent just before the combine (as the finished bodies are checked).
    static func addCombine(_ f: FusionTimeline.Feature, doc: inout CADDocument) throws {
        guard let target = f.targetBody, let tools = f.toolBodies, !tools.isEmpty else { throw Skip("corpi di combina non letti") }
        let operation: CombineSpec.Operation
        switch f.operation {
        case "join": operation = .join
        case "cut": operation = .cut
        case "intersect": operation = .intersect
        default: throw Skip("operazione di combina «\(f.operation ?? "?")» non convertita")
        }
        let built = DesignEvaluator.evaluate(doc, revision: "fusion-combine").bodies
        var used = Set<UUID>()
        func find(_ b: FusionTimeline.Body) -> UUID? {
            guard let hit = built.first(where: { !used.contains($0.id) && same(b, $0.mesh) }) else { return nil }
            used.insert(hit.id)
            return hit.id
        }
        guard let targetID = find(target) else { throw Skip("corpo obiettivo «\(target.name)» non ritrovato") }
        var toolIDs: [UUID] = []
        for b in tools {
            guard let id = find(b) else { throw Skip("corpo strumento «\(b.name)» non ritrovato") }
            toolIDs.append(id)
        }
        doc.timeline.append(TimelineItem(.feature(Feature(name: f.name, kind: .combine(CombineSpec(target: targetID, tools: toolIDs, operation: operation,
                                                                                                   keepTools: f.keepTools ?? false))))))
    }

    // MARK: Geometry

    static func closest(_ p: Vec3, on line: [Vec3]) -> Vec3 {
        var best = line.first ?? p, d = Double.infinity
        for (a, b) in zip(line, line.dropFirst()) {
            let ab = b - a, l2 = ab.dot(ab)
            let t = l2 > 0 ? max(0, min(1, (p - a).dot(ab) / l2)) : 0
            let q = a + ab * t
            if (q - p).length < d { d = (q - p).length; best = q }
        }
        return best
    }

    static func distance(_ p: Vec3, to line: [Vec3]) -> Double { (closest(p, on: line) - p).length }

    /// Same body as Fusion's: volume within 0.5 % and the same extent within 0.05 mm (or 0.2 %).
    static func same(_ b: FusionTimeline.Body, _ mesh: Mesh) -> Bool {
        guard let box = mesh.bounds else { return false }
        let lo = v3(b.min), hi = v3(b.max)
        let tol = max(0.05, 2e-3 * (hi - lo).length)
        return abs(mesh.volume - b.volume) <= max(5e-3 * b.volume, 1)
            && (box.min - lo).length < tol && (box.max - hi).length < tol
    }
}

extension BodySnapshot {
    /// The point lies on the face (within 0.01 mm of one of its triangles).
    func contains(_ p: Vec3, onFace id: FaceID) -> Bool {
        guard let f = faces.firstIndex(where: { $0.id == id }) else { return false }
        for t in 0..<triangleFace.count where Int(triangleFace[t]) == f {
            let a = positions[Int(triangles[t * 3])], b = positions[Int(triangles[t * 3 + 1])], c = positions[Int(triangles[t * 3 + 2])]
            let n = (b - a).cross(c - a)
            guard n.length > 1e-12 else { continue }
            let k = n.normalized
            guard abs((p - a).dot(k)) < 0.01 else { continue }
            let q = p - k * (p - a).dot(k)
            func side(_ u: Vec3, _ v: Vec3) -> Double { (v - u).cross(q - u).dot(k) }
            if side(a, b) >= -1e-9, side(b, c) >= -1e-9, side(c, a) >= -1e-9 { return true }
        }
        return false
    }
}
