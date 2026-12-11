import Foundation
import Testing
@testable import CADCore

private typealias F = FusionTimeline

/// A bracket as the add-in describes it: parameters, a dimensioned sketch (60 × 40 with a Ø8
/// hole in the middle), extruded by «spessore», one vertical edge rounded R3.
private func bracket() -> FusionTimeline {
    let pts = [F.Point(id: "p1", x: 0, y: 0, fixed: true), F.Point(id: "p2", x: 60, y: 0), F.Point(id: "p3", x: 60, y: 40), F.Point(id: "p4", x: 0, y: 40),
               F.Point(id: "p5", x: 30, y: 20)]
    let curves = [F.Curve(type: "line", id: "l1", start: "p1", end: "p2"), F.Curve(type: "line", id: "l2", start: "p2", end: "p3"),
                  F.Curve(type: "line", id: "l3", start: "p3", end: "p4"), F.Curve(type: "line", id: "l4", start: "p4", end: "p1"),
                  F.Curve(type: "circle", id: "c1", center: "p5", radius: 4)]
    let sketch = F.Sketch(id: "S1", name: "Schizzo1", points: pts, curves: curves,
                          constraints: [F.Constraint(type: "horizontal", a: "l1"), F.Constraint(type: "horizontal", a: "l3"),
                                        F.Constraint(type: "vertical", a: "l2"), F.Constraint(type: "vertical", a: "l4")],
                          dimensions: [F.Dimension(type: "distance", a: "l1", value: 60, expression: "larghezza"),
                                       F.Dimension(type: "vertical", a: "l2", value: 40, expression: "40 mm"),
                                       F.Dimension(type: "diameter", a: "c1", value: 8, expression: "foro"),
                                       F.Dimension(type: "horizontal", a: "p1", b: "p5", value: 30, expression: "larghezza / 2"),
                                       F.Dimension(type: "vertical", a: "p1", b: "p5", value: 20, expression: "d7 / 2")],
                          profiles: [F.Profile(id: "P0", area: 2400 - .pi * 16, min: [0, 0], max: [60, 40])])
    return FusionTimeline(
        parameters: [F.Parameter(name: "larghezza", expression: "60 mm", value: 60, isUser: true),
                     F.Parameter(name: "spessore", expression: "5 mm", value: 5, comment: "lamiera", isUser: true),
                     F.Parameter(name: "foro", expression: "8 mm", value: 8, isUser: true),
                     F.Parameter(name: "d7", expression: "40 mm", value: 40, isUser: false)],
        sketches: [sketch],
        features: [F.Feature(type: "extrude", name: "Estrusione1", operation: "newBody", profiles: ["S1/P0"],
                             extent: F.Extent(type: "distance", distance: 5, expression: "spessore")),
                   F.Feature(type: "fillet", name: "Raccordo1", edges: [[[60, 40, 0], [60, 40, 2.5], [60, 40, 5]]], size: 3)],
        bodies: [F.Body(name: "Staffa", volume: (2400 - .pi * 16) * 5 - (9 - .pi * 9 / 4) * 5, min: [0, 0, 0], max: [60, 40, 5])])
}

@Test func fusionBracketComesInEditable() throws {
    let (doc, report) = FusionImport.convert(bracket(), meshes: [])
    #expect(report.editable == ["Staffa"] && report.meshes.isEmpty && report.skipped.isEmpty, "\(report.summary)")
    #expect(doc.parameters.map(\.name) == ["larghezza", "spessore", "foro"])
    #expect(doc.parameters.map(\.expression) == ["60", "5", "8"] && doc.parameters[1].comment == "lamiera")
    let sketch = try #require(doc.sketches.first)
    // Every constraint and dimension kept; the expressions that name a parameter too (d7, a
    // model parameter, inlined).
    let dims = sketch.constraints.filter { $0.kind.value != nil }
    #expect(dims.count == 5)
    #expect(Set(dims.compactMap(\.expression)) == ["larghezza", "foro", "larghezza / 2"])
    let extrude = try #require(doc.features.first { if case .extrude = $0.kind { true } else { false } })
    #expect(extrude.expressions["height"] == "spessore" && extrude.name == "Staffa")
    #expect(doc.features.contains { if case let .chamfer(c) = $0.kind { c.profile == .round && c.distance == 3 } else { false } })
    #expect(doc.sketchLinks.count == 1)

    // Editable for real: a wider bracket, the hole stays in the middle, the round follows.
    var wider = doc
    wider.parameters[0].expression = "80"
    for id in try wider.applyParameters() { if let s = wider.sketches.first(where: { $0.id == id }) { wider.regenerate(from: s) } }
    let (bodies, issues) = DesignEvaluator.evaluate(wider, revision: "w")
    #expect(issues.isEmpty, "\(issues)")
    let box = try #require(bodies.first?.mesh.bounds)
    #expect(abs(box.max.x - 80) < 1e-6 && abs(box.max.z - 5) < 1e-6)
    let hole = try #require(bodies.first?.snapshot.faces.compactMap { f -> Vec3? in if case let .cylinder(o, _, r) = f.surface, abs(r - 4) < 1e-6 { o } else { nil } }.first)
    #expect(abs(hole.x - 40) < 1e-6)
    #expect(abs(bodies[0].mesh.volume - ((3200 - .pi * 16) * 5 - (9 - .pi * 9 / 4) * 5)) < 0.005 * 16000)
}

@Test func fusionFeaturesNotConvertedFallBackToTheirMesh() throws {
    // A loft (not converted): the body comes in as the mesh Fusion made.
    let cube = try PrimitiveKernel.build(Feature(name: "c", kind: .box(width: 10, depth: 10, height: 10), position: Vec3(0, 0, 0))).mesh
    let mesh = Feature(name: "Tappo", kind: .importedMesh(ImportedMesh(mesh: cube, source: "Tappo.f3d")), color: PartColor(hex: "#C81E1E")!)
    let t = FusionTimeline(features: [F.Feature(type: "loft", name: "Loft1")],
                           bodies: [F.Body(name: "Tappo", volume: 1000, min: [-5, -5, 0], max: [5, 5, 10], mesh: 0)])
    let (doc, report) = FusionImport.convert(t, meshes: [mesh])
    #expect(report.editable.isEmpty && report.meshes == ["Tappo"] && report.skipped == ["Loft1: tipo loft non ancora convertito"])
    #expect(doc.features.count == 1 && doc.features[0].color == mesh.color)
    // A mix: the bracket rebuilt, a second body only as mesh.
    var mixed = bracket()
    mixed.features.append(F.Feature(type: "loft", name: "Loft1"))
    mixed.bodies.append(F.Body(name: "Tappo", volume: 1000, min: [-5, -5, 0], max: [5, 5, 10], mesh: 0))
    let (both, r2) = FusionImport.convert(mixed, meshes: [mesh])
    #expect(r2.editable == ["Staffa"] && r2.meshes == ["Tappo"])
    #expect(DesignEvaluator.evaluate(both, revision: "m").bodies.count == 2)
}

@Test func fusionRebuiltBodyThatDiffersIsHiddenAndReplaced() throws {
    // Fusion says the bracket is 8 thick (a feature we do not see changed it): the rebuilt one does
    // not match, so it is hidden and flagged, and the mesh stands in.
    var t = bracket()
    t.bodies[0] = F.Body(name: "Staffa", volume: 18000, min: [0, 0, 0], max: [60, 40, 8], mesh: 0)
    let cube = try PrimitiveKernel.build(Feature(name: "c", kind: .box(width: 60, depth: 40, height: 8), position: Vec3(30, 20, 0))).mesh
    let mesh = Feature(name: "Staffa", kind: .importedMesh(ImportedMesh(mesh: cube, source: "x.f3d")))
    let (doc, report) = FusionImport.convert(t, meshes: [mesh])
    #expect(report.editable.isEmpty && report.meshes == ["Staffa"])
    #expect(doc.features.contains { $0.name.hasPrefix("⚠︎") && !$0.isVisible })
}

@Test func fusionRevolveAndDecodeFromTheFtk() throws {
    // A Ø20 × 30 pin revolved on the XZ plane about its axis line, stored as the add-in writes it.
    let pts = [F.Point(id: "a", x: 0, y: 0), F.Point(id: "b", x: 10, y: 0), F.Point(id: "c", x: 10, y: 30), F.Point(id: "d", x: 0, y: 30)]
    let sketch = F.Sketch(id: "S", name: "Profilo", origin: [0, 0, 0], xAxis: [1, 0, 0], yAxis: [0, 0, 1], points: pts,
                          curves: [F.Curve(type: "line", id: "l1", start: "a", end: "b"), F.Curve(type: "line", id: "l2", start: "b", end: "c"),
                                   F.Curve(type: "line", id: "l3", start: "c", end: "d"), F.Curve(type: "line", id: "axis", start: "d", end: "a")],
                          dimensions: [F.Dimension(type: "distance", a: "l2", value: 30, expression: "altezza")],
                          profiles: [F.Profile(id: "P0", area: 300, min: [0, 0], max: [10, 30])])
    let t = FusionTimeline(parameters: [F.Parameter(name: "altezza", expression: "30 mm", value: 30, isUser: true)], sketches: [sketch],
                           features: [F.Feature(type: "revolve", name: "Rivoluzione1", operation: "newBody", profiles: ["S/P0"],
                                                axis: F.Axis(curve: "axis"), angle: 360)],
                           bodies: [F.Body(name: "Perno", volume: .pi * 100 * 30, min: [-10, -10, 0], max: [10, 10, 30])])
    var json = try JSONSerialization.jsonObject(with: CADDocument().encoded()) as! [String: Any]
    json["fusion"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(t))
    let doc = try CADDocument.decode(JSONSerialization.data(withJSONObject: json))
    #expect(doc.importReport?.hasPrefix("Da Fusion: 1 corpo modificabile") == true, "\(doc.importReport ?? "")")
    #expect(doc.features.contains { if case .revolve = $0.kind { $0.name == "Perno" } else { false } })
    // Saved, it is a plain design.
    #expect(!String(decoding: try doc.encoded(), as: UTF8.self).contains("\"fusion\""))
}

@Test func fusionExpressionsBecomeOurs() {
    let p: [String: F.Parameter] = ["a": F.Parameter(name: "a", expression: "10 mm", value: 10, isUser: true),
                                    "d3": F.Parameter(name: "d3", expression: "a * 2", value: 20, isUser: false),
                                    "d4": F.Parameter(name: "d4", expression: "3 cm", value: 30, isUser: false)]
    let users = ["a": 10.0]
    #expect(FusionImport.translate("a / 2 + 1 mm", value: 6, parameters: p, users: users) == "a / 2 + 1")
    #expect(FusionImport.translate("d3 + 5 mm", value: 25, parameters: p, users: users) == "(a * 2) + 5")
    #expect(FusionImport.translate("2 cm", value: 20, parameters: p, users: users) == nil)            // plain number: no expression
    #expect(FusionImport.translate("2 cm", value: 20, parameters: p, users: users, keepPlain: true) == "2 * 10")
    #expect(FusionImport.translate("a + d4", value: 40, parameters: p, users: users) == "a + (3 * 10)")
    #expect(FusionImport.translate("a * 3", value: 31, parameters: p, users: users) == nil)           // does not give the value
    #expect(FusionImport.translate("unknown + 1", value: 1, parameters: p, users: users) == nil)
}

/// The bracket's sketch extruded another way: the extent (and where Fusion measured it on the
/// result), the body Fusion made (z from `lo` to `hi`), no round.
private func bracket(_ extent: F.Extent, lo: Double, hi: Double) -> FusionTimeline {
    var t = bracket()
    t.features = [F.Feature(type: "extrude", name: "Estrusione1", operation: "newBody", profiles: ["S1/P0"], extent: extent)]
    t.bodies = [F.Body(name: "Staffa", volume: (2400 - .pi * 16) * (hi - lo), min: [0, 0, lo], max: [60, 40, hi])]
    return t
}

@Test func fusionExtentsTwoSidesOffsetStartAndToAnObject() throws {
    // Two sides: «spessore» up, 3 mm down — one extrusion from −3, its height both expressions.
    let two = bracket(F.Extent(type: "twoSides", distance: 5, expression: "spessore", distance2: 3, expression2: "3 mm",
                               measuredStart: -3, measuredEnd: 5), lo: -3, hi: 5)
    let (d1, r1) = FusionImport.convert(two, meshes: [])
    #expect(r1.editable == ["Staffa"] && r1.skipped.isEmpty, "\(r1.summary)")
    let e1 = try #require(d1.features.first)
    #expect(e1.expressions["height"]?.replacingOccurrences(of: " ", with: "") == "(spessore)+(3)", "\(e1.expressions)")
    // Still editable: thicker, the two sides follow.
    var thicker = d1
    thicker.parameters[1].expression = "7"
    _ = try thicker.applyParameters()
    let b1 = try #require(DesignEvaluator.evaluate(thicker, revision: "t").bodies.first?.mesh.bounds)
    #expect(abs(b1.min.z + 3) < 1e-6 && abs(b1.max.z - 7) < 1e-6)

    // Starting 10 mm off the sketch, 5 thick.
    let offset = bracket(F.Extent(type: "distance", distance: 5, expression: "spessore", start: 10, startExpression: "10 mm",
                                  measuredStart: 10, measuredEnd: 15), lo: 10, hi: 15)
    let (d2, r2) = FusionImport.convert(offset, meshes: [])
    #expect(r2.editable == ["Staffa"] && r2.skipped.isEmpty, "\(r2.summary)")
    #expect(d2.features.first?.expressions["height"] == "spessore")

    // To an object: the length Fusion measured, said in the report.
    let toFace = bracket(F.Extent(type: "ToEntityExtentDefinition", measuredStart: 0, measuredEnd: 12), lo: 0, hi: 12)
    let (d3, r3) = FusionImport.convert(toFace, meshes: [])
    #expect(r3.editable == ["Staffa"] && r3.notes.count == 1 && r3.summary.contains("non parametrica"), "\(r3.summary)")
    #expect(d3.features.first?.expressions["height"] == nil)
    // Without Fusion's measure it cannot be rebuilt: the mesh stands in.
    let unknown = bracket(F.Extent(type: "ToEntityExtentDefinition"), lo: 0, hi: 12)
    #expect(FusionImport.convert(unknown, meshes: []).1.skipped.count == 1)
}

@Test func fusionHolesWithTheirKindAndPatternsAndMirrors() throws {
    // A counterbored hole on the bracket, then a pattern of it (two more, 15 mm apart along X).
    var t = bracket()
    t.features = [t.features[0],
                  F.Feature(type: "hole", name: "Foro1", centers: [[10, 10, 5]], direction: [0, 0, -1], diameter: 4.5, depth: nil),
                  F.Feature(type: "pattern", name: "Serie1")]
    t.features[1].style = "counterbore"; t.features[1].headDiameter = 8; t.features[1].counterboreDepth = 2
    t.features[1].diameterExpression = "foro - 3.5 mm"
    t.features[2].inputs = ["Foro1"]
    t.features[2].transforms = [[[1, 0, 0, 15], [0, 1, 0, 0], [0, 0, 1, 0]], [[1, 0, 0, 30], [0, 1, 0, 0], [0, 0, 1, 0]]]
    t.bodies = []
    let (doc, report) = FusionImport.convert(t, meshes: [])
    #expect(report.skipped.isEmpty && report.notes.contains { $0.contains("Serie1") && $0.contains("2 copie") }, "\(report.summary)")
    let holes = doc.features.compactMap { f -> HoleSpec? in if case let .hole(s) = f.kind { s } else { nil } }
    #expect(holes.count == 3 && holes.allSatisfy { $0.style == .counterbore && $0.headDiameter == 8 && $0.counterboreDepth == 2 && $0.diameter == 4.5 })
    #expect(Set(holes.flatMap(\.centers).map(\.x)) == [10, 25, 40])
    #expect(doc.features.first { $0.name == "Foro1" }?.expressions["diameter"] != nil)
    // The rebuilt bracket has the three counterbores.
    let body = try #require(DesignEvaluator.evaluate(doc, revision: "h").bodies.first)
    let bore = Double.pi * 2.25 * 2.25 * 3 + Double.pi * 16 * 2
    #expect(abs(body.mesh.volume - ((2400 - .pi * 16) * 5 - 3 * bore)) < 0.02 * 3 * bore)

    // A boss mirrored across the YZ plane (x → −x): its copy on the other side, same height.
    var m = bracket()
    m.features = [m.features[0], F.Feature(type: "mirror", name: "Specchio1")]
    m.features[1].inputs = ["Estrusione1"]
    m.features[1].transforms = [[[-1, 0, 0, 0], [0, 1, 0, 0], [0, 0, 1, 0]]]
    m.bodies = []
    let (mdoc, mreport) = FusionImport.convert(m, meshes: [])
    #expect(mreport.skipped.isEmpty, "\(mreport.summary)")
    let bodies = DesignEvaluator.evaluate(mdoc, revision: "m").bodies
    #expect(bodies.count == 2)
    let boxes = bodies.compactMap(\.mesh.bounds)
    #expect(boxes.contains { abs($0.min.x + 60) < 1e-6 && abs($0.max.x) < 1e-6 && abs($0.min.z) < 1e-6 && abs($0.max.z - 5) < 1e-6 },
            "\(boxes.map { ($0.min, $0.max) })")
    // The copy follows the sketch too: a wider bracket, both sides wider.
    var wider = mdoc
    wider.parameters[0].expression = "80"
    for id in try wider.applyParameters() { if let s = wider.sketches.first(where: { $0.id == id }) { wider.regenerate(from: s) } }
    let wide = DesignEvaluator.evaluate(wider, revision: "w").bodies.compactMap(\.mesh.bounds)
    #expect(wide.contains { abs($0.min.x + 80) < 1e-6 } && wide.contains { abs($0.max.x - 80) < 1e-6 })

    // A pattern of bodies: not converted yet, said so.
    var b = bracket()
    b.features = [b.features[0], F.Feature(type: "pattern", name: "Serie corpi")]
    b.features[1].inputKind = "BRepBody"
    #expect(FusionImport.convert(b, meshes: []).1.skipped.contains { $0.contains("corpi") })
}

@Test func fusionCombineFindsItsBodiesAndJoinsOrCuts() throws {
    // Two 20 × 20 × 10 blocks overlapping by half in X, from two sketches; «Combina»: the second
    // cut from the first (Fusion gives both bodies as they were just before it).
    func square(_ p: String) -> [F.Curve] {
        (1...4).map { k in F.Curve(type: "line", id: "\(p)l\(k)", start: "\(p)\(k)", end: "\(p)\(k % 4 + 1)") }
    }
    let pts = [F.Point(id: "a1", x: 0, y: 0), F.Point(id: "a2", x: 20, y: 0), F.Point(id: "a3", x: 20, y: 20), F.Point(id: "a4", x: 0, y: 20)]
    let sketch = F.Sketch(id: "S1", name: "Schizzo1", points: pts, curves: square("a"), profiles: [F.Profile(id: "PA", area: 400, min: [0, 0], max: [20, 20])])
    let pts2 = [F.Point(id: "c1", x: 10, y: 0), F.Point(id: "c2", x: 30, y: 0), F.Point(id: "c3", x: 30, y: 20), F.Point(id: "c4", x: 10, y: 20)]
    let sketch2 = F.Sketch(id: "S2", name: "Schizzo2", points: pts2, curves: square("c"), profiles: [F.Profile(id: "PC", area: 400, min: [10, 0], max: [30, 20])])
    let a = F.Body(name: "Corpo1", volume: 4000, min: [0, 0, 0], max: [20, 20, 10])
    let c = F.Body(name: "Corpo2", volume: 4000, min: [10, 0, 0], max: [30, 20, 10])
    var combine = F.Feature(type: "combine", name: "Combina1", operation: "cut")
    combine.targetBody = a
    combine.toolBodies = [c]
    let t = FusionTimeline(sketches: [sketch, sketch2],
                           features: [F.Feature(type: "extrude", name: "Estrusione1", operation: "newBody", profiles: ["S1/PA"], extent: F.Extent(type: "distance", distance: 10)),
                                      F.Feature(type: "extrude", name: "Estrusione2", operation: "newBody", profiles: ["S2/PC"], extent: F.Extent(type: "distance", distance: 10)),
                                      combine],
                           bodies: [F.Body(name: "Corpo1", volume: 2000, min: [0, 0, 0], max: [10, 20, 10])])
    let (doc, report) = FusionImport.convert(t, meshes: [])
    #expect(report.skipped.isEmpty && report.editable == ["Corpo1"], "\(report.summary)")
    let spec = try #require(doc.features.compactMap { if case let .combine(s) = $0.kind { s } else { nil } }.first)
    #expect(spec.operation == .cut && spec.tools.count == 1 && !spec.keepTools)
    // A combine whose bodies are not among ours: said, not guessed.
    var lost = t
    lost.features[2].toolBodies = [F.Body(name: "Altro", volume: 999, min: [100, 0, 0], max: [110, 10, 10])]
    let (_, r2) = FusionImport.convert(lost, meshes: [])
    #expect(r2.skipped.contains { $0.contains("Combina1") && $0.contains("Altro") })
}

@Test func fusionPatternOfBodiesMakesEachCopyABody() throws {
    // A 10 × 10 × 5 block, patterned as a body: two copies 20 and 40 mm along X, then mirrored
    // across the plane x = −10 (each copy a body of its own, as in Fusion).
    func square(_ p: String) -> [F.Curve] {
        (1...4).map { k in F.Curve(type: "line", id: "\(p)l\(k)", start: "\(p)\(k)", end: "\(p)\(k % 4 + 1)") }
    }
    let pts = [F.Point(id: "a1", x: 0, y: 0), F.Point(id: "a2", x: 10, y: 0), F.Point(id: "a3", x: 10, y: 10), F.Point(id: "a4", x: 0, y: 10)]
    let sketch = F.Sketch(id: "S1", name: "Schizzo1", points: pts, curves: square("a"), profiles: [F.Profile(id: "PA", area: 100, min: [0, 0], max: [10, 10])])
    let block = F.Body(name: "Blocco", volume: 500, min: [0, 0, 0], max: [10, 10, 5])
    var pattern = F.Feature(type: "pattern", name: "Serie1")
    pattern.inputKind = "BRepBody"; pattern.inputs = []; pattern.inputBodies = [block]
    pattern.transforms = [[[1, 0, 0, 20], [0, 1, 0, 0], [0, 0, 1, 0]], [[1, 0, 0, 40], [0, 1, 0, 0], [0, 0, 1, 0]]]
    var mirror = F.Feature(type: "mirror", name: "Specchio1")
    mirror.inputKind = "BRepBody"; mirror.inputs = []; mirror.inputBodies = [block]
    mirror.transforms = [[[-1, 0, 0, -20], [0, 1, 0, 0], [0, 0, 1, 0]]]
    let t = FusionTimeline(sketches: [sketch],
                           features: [F.Feature(type: "extrude", name: "Estrusione1", operation: "newBody", profiles: ["S1/PA"], extent: F.Extent(type: "distance", distance: 5)),
                                      pattern, mirror],
                           bodies: [block, F.Body(name: "Blocco (1)", volume: 500, min: [20, 0, 0], max: [30, 10, 5]),
                                    F.Body(name: "Blocco (2)", volume: 500, min: [40, 0, 0], max: [50, 10, 5]),
                                    F.Body(name: "Blocco (3)", volume: 500, min: [-30, 0, 0], max: [-20, 10, 5])])
    let (doc, report) = FusionImport.convert(t, meshes: [])
    #expect(report.skipped.isEmpty && report.editable.count == 4 && report.meshes.isEmpty, "\(report.summary)")
    let (bodies, issues) = DesignEvaluator.evaluate(doc, revision: "p")
    #expect(issues.isEmpty && bodies.count == 4, "\(issues)")
    #expect(bodies.allSatisfy { abs($0.mesh.volume - 500) < 1e-6 && MeshValidator.validate($0.mesh).isWatertight })
    // A deformation is refused, not applied.
    var sheared = PatternSpec(body: UUID(), kind: .rectangular, placements: [[1, 0.5, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0]])
    #expect(throws: KernelError.self) { try sheared.validate() }
    sheared.placements = [[1, 0, 0, 5, 0, 1, 0, 0, 0, 0, 1, 0]]
    #expect((try? sheared.validate()) != nil)
}

@Test func fusionComponentPlacedThreeTimesIsRebuiltOnceAndCopied() throws {
    // A «Distanziale» component (10 × 10 × 5 block) placed three times: at the origin, 30 mm
    // along X, and 60 mm along X turned a quarter about Z around its corner.
    func square(_ p: String) -> [F.Curve] {
        (1...4).map { k in F.Curve(type: "line", id: "\(p)l\(k)", start: "\(p)\(k)", end: "\(p)\(k % 4 + 1)") }
    }
    let pts = [F.Point(id: "a1", x: 0, y: 0), F.Point(id: "a2", x: 10, y: 0), F.Point(id: "a3", x: 10, y: 10), F.Point(id: "a4", x: 0, y: 10)]
    let sketch = F.Sketch(id: "S1", name: "Schizzo1", points: pts, curves: square("a"), profiles: [F.Profile(id: "PA", area: 100, min: [0, 0], max: [10, 10])])
    var extrude = F.Feature(type: "extrude", name: "Estrusione1", operation: "newBody", profiles: ["S1/PA"], extent: F.Extent(type: "distance", distance: 5))
    extrude.component = "comp-1"
    var t = FusionTimeline(sketches: [sketch], features: [extrude],
                           bodies: [F.Body(name: "Distanziale:1 · Corpo1", volume: 500, min: [0, 0, 0], max: [10, 10, 5]),
                                    F.Body(name: "Distanziale:2 · Corpo1", volume: 500, min: [30, 0, 0], max: [40, 10, 5]),
                                    F.Body(name: "Distanziale:3 · Corpo1", volume: 500, min: [50, 0, 0], max: [60, 10, 5])])
    t.components = [F.Component(id: "comp-1", name: "Distanziale", copies: [
        [[1, 0, 0, 30], [0, 1, 0, 0], [0, 0, 1, 0]],
        [[0, -1, 0, 60], [1, 0, 0, 0], [0, 0, 1, 0]],
    ])]
    let (doc, report) = FusionImport.convert(t, meshes: [])
    #expect(report.skipped.isEmpty && report.editable.count == 3 && report.meshes.isEmpty, "\(report.summary)")
    #expect(report.notes.contains { $0.contains("Distanziale: 3 volte") })
    // Editable once for all: the block 5 → 8 thick in its one extrusion, every copy follows.
    var thicker = doc
    let i = try #require(thicker.features.firstIndex { if case .extrude = $0.kind { true } else { false } })
    if case let .extrude(profile, _) = thicker.features[i].kind { thicker.features[i].kind = .extrude(profile: profile, height: 8) }
    let bodies = DesignEvaluator.evaluate(thicker, revision: "t").bodies
    #expect(bodies.count == 3 && bodies.allSatisfy { abs($0.mesh.volume - 800) < 1e-6 && abs(($0.mesh.bounds?.max.z ?? 0) - 8) < 1e-9 })
}

@Test func fusionRebuiltBodyIsCheckedOnItsShapeNotOnlyVolumeAndExtent() throws {
    let (doc, _) = FusionImport.convert(bracket(), meshes: [])
    let rebuilt = try #require(DesignEvaluator.evaluate(doc, revision: "a").bodies.first?.mesh)
    var t = bracket()
    t.bodies[0].mesh = 0
    // Fusion's mesh is the shape rebuilt: editable, the mesh dropped.
    let same = Feature(name: "Staffa", kind: .importedMesh(ImportedMesh(mesh: rebuilt, source: "x.f3d")))
    let (d1, r1) = FusionImport.convert(t, meshes: [same])
    #expect(r1.editable == ["Staffa"] && r1.meshes.isEmpty, "\(r1.details)")
    #expect(!d1.features.contains { if case .importedMesh = $0.kind { true } else { false } })

    // Fusion's has one more hole, Ø2 (a feature that did not come in): 16 mm³ out of 11 700,
    // within the volume tolerance and the same extent, yet not the same shape. The mesh stays,
    // the rebuilt body is hidden, and the report says why.
    var drilled = doc
    drilled.timeline.append(TimelineItem(.feature(Feature(name: "Forellino", kind: .hole(HoleSpec(
        centers: [Vec3(10, 10, 5)], direction: Vec3(0, 0, -1), style: .simple, fit: .manual, size: nil, diameter: 2, depth: nil))))))
    let (bodies, issues) = DesignEvaluator.evaluate(drilled, revision: "b")
    #expect(issues.isEmpty, "\(issues)")
    let holed = try #require(bodies.first?.mesh)
    #expect(abs(holed.volume - rebuilt.volume) > 10 && abs(holed.volume - rebuilt.volume) < 0.005 * rebuilt.volume)
    let other = Feature(name: "Staffa", kind: .importedMesh(ImportedMesh(mesh: holed, source: "x.f3d")))
    let (d2, r2) = FusionImport.convert(t, meshes: [other])
    #expect(r2.editable.isEmpty && r2.meshes == ["Staffa"], "\(r2.details)")
    #expect(r2.causes["Staffa"]?.contains { $0.contains("forma") } == true, "\(r2.details)")
    #expect(d2.features.contains { $0.name.hasPrefix("⚠︎") && !$0.isVisible })

    // The check itself: a missing hole is found whichever mesh has it, the same mesh matches.
    let tol = MeshDeviation.tolerance(for: rebuilt)
    #expect(MeshDeviation.compare(rebuilt, rebuilt, tolerance: tol).matches)
    let d = MeshDeviation.compare(rebuilt, holed, tolerance: tol)
    #expect(!d.matches && d.missed > 20)
    let at = try #require(d.worst)
    #expect(abs(at.x - 10) < 3 && abs(at.y - 10) < 3, "the difference is where the hole is: \(at)")
}

@Test func fusionReportSaysWhyABodyStayedAMeshAndWhatFusionCouldNotRead() throws {
    let cube = try PrimitiveKernel.build(Feature(name: "c", kind: .box(width: 10, depth: 10, height: 10), position: Vec3(0, 0, 0))).mesh
    let mesh = Feature(name: "Perno:1 · Tappo", kind: .importedMesh(ImportedMesh(mesh: cube, source: "Tappo.f3d")))
    var loft = F.Feature(type: "LoftFeature", name: "Loft1")
    loft.bodies = ["Tappo"]
    var t = FusionTimeline(features: [loft], bodies: [F.Body(name: "Perno:1 · Tappo", volume: 1000, min: [-5, -5, 0], max: [5, 5, 10], mesh: 0)])
    t.notes = ["Schizzo3: curva non letta"]
    let (_, report) = FusionImport.convert(t, meshes: [mesh])
    // The feature Fusion says made the body (named there without its occurrence) is its cause.
    #expect(report.causes == ["Perno:1 · Tappo": ["Loft1: tipo LoftFeature non ancora convertito"]])
    #expect(report.unread == ["Schizzo3: curva non letta"])
    let text = report.details
    #expect(text.contains("COME MESH") && text.contains("      Loft1: tipo LoftFeature") && text.contains("NON LETTE IN FUSION"))
    // In the file: the report comes with the document, and an add-in that could not read the
    // history at all says so instead of passing for a plain mesh design.
    let plain = try CADDocument(features: [mesh]).encoded()
    var json = try #require(JSONSerialization.jsonObject(with: plain) as? [String: Any])
    json["fusionError"] = "cronologia non letta: AttributeError"
    let failed = try CADDocument.decode(JSONSerialization.data(withJSONObject: json))
    #expect(failed.importReport == "Da Fusion: solo mesh, cronologia non letta" && failed.importDetails?.contains("AttributeError") == true)
    json["fusionError"] = nil
    json["fusion"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(t))
    let opened = try CADDocument.decode(JSONSerialization.data(withJSONObject: json))
    #expect(opened.importDetails == text)
}

@Test func fusionSurveyOfAFolderRanksWhatKeepsBodiesAsMeshes() throws {
    func file(_ t: FusionTimeline?, meshes: [Feature], error: String? = nil) throws -> Data {
        var json = try #require(JSONSerialization.jsonObject(with: CADDocument(features: meshes).encoded()) as? [String: Any])
        if let t { json["fusion"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(t)) }
        if let error { json["fusionError"] = error }
        return try JSONSerialization.data(withJSONObject: json)
    }
    let cube = try PrimitiveKernel.build(Feature(name: "c", kind: .box(width: 10, depth: 10, height: 10), position: Vec3(0, 0, 0))).mesh
    func mesh(_ name: String, source: String = "Pezzo.f3d") -> Feature { Feature(name: name, kind: .importedMesh(ImportedMesh(mesh: cube, source: source))) }
    func swept(_ body: String) -> FusionTimeline {
        var f = F.Feature(type: "SweepFeature", name: "Sweep di \(body)")
        f.bodies = [body]
        return FusionTimeline(features: [f], bodies: [F.Body(name: body, volume: 1000, min: [-5, -5, 0], max: [5, 5, 10], mesh: 0)])
    }
    var survey = FusionSurvey()
    try survey.add("a/Staffa.ftk", data: file(bracket(), meshes: []))                       // rebuilt
    try survey.add("a/Tubo.ftk", data: file(swept("Tubo"), meshes: [mesh("Tubo")]))         // a sweep
    try survey.add("a/Curva.ftk", data: file(swept("Curva"), meshes: [mesh("Curva")]))      // another
    try survey.add("b/Vecchio.ftk", data: file(nil, meshes: [mesh("Corpo1")]))              // exported without history
    try survey.add("b/Rotto.ftk", data: file(nil, meshes: [mesh("Corpo1")], error: "cronologia non letta: KeyError"))
    try survey.add("b/Mio.ftk", data: file(nil, meshes: []))                                // drawn here: not counted
    try survey.add("b/Scansione.ftk", data: file(nil, meshes: [mesh("Scan", source: "scan.stl")]))
    #expect(survey.files.count == 5 && survey.native == 2 && survey.editable == 1 && survey.meshes == 4)
    // The same reason whichever feature and body it comes from, counted once per body.
    #expect(survey.bodyCauses == ["tipo SweepFeature non ancora convertito": 2])
    #expect(survey.featureReasons == ["tipo SweepFeature non ancora convertito": 2])
    #expect(FusionSurvey.reason("Combina1: corpo strumento «Utensile» non ritrovato") == "corpo strumento «…» non ritrovato")
    #expect(FusionSurvey.reason("ricostruito con volume e ingombro giusti, ma la forma non è quella di Fusion: 31.4 mm² di superficie diversa vicino a (10.0, 10.0, 2.5)")
            == "forma diversa da quella di Fusion dopo la ricostruzione")
    #expect(survey.headline == "Da Fusion: 5 disegni, 1 corpi modificabili su 5 (20 %)")
    let text = survey.text
    #expect(text.contains("Disegni tutti modificabili: 1, in parte: 0, solo mesh: 2, senza cronologia: 2"))
    #expect(text.contains("     2  tipo SweepFeature non ancora convertito") && text.contains("b/Rotto.ftk: solo mesh (1), cronologia non letta: KeyError"))
}

@Test func fusionExtrusionThatIntersectsAndRoundThatFollowsItsParameter() throws {
    // Two 20 × 20 × 10 blocks overlapping by half in X: the second extrusion «interseca», what
    // stays is the half they share.
    func square(_ p: String) -> [F.Curve] {
        (1...4).map { k in F.Curve(type: "line", id: "\(p)l\(k)", start: "\(p)\(k)", end: "\(p)\(k % 4 + 1)") }
    }
    let pts = [F.Point(id: "a1", x: 0, y: 0), F.Point(id: "a2", x: 20, y: 0), F.Point(id: "a3", x: 20, y: 20), F.Point(id: "a4", x: 0, y: 20)]
    let sketch = F.Sketch(id: "S1", name: "Schizzo1", points: pts, curves: square("a"), profiles: [F.Profile(id: "PA", area: 400, min: [0, 0], max: [20, 20])])
    let pts2 = [F.Point(id: "c1", x: 10, y: 0), F.Point(id: "c2", x: 30, y: 0), F.Point(id: "c3", x: 30, y: 20), F.Point(id: "c4", x: 10, y: 20)]
    let sketch2 = F.Sketch(id: "S2", name: "Schizzo2", points: pts2, curves: square("c"), profiles: [F.Profile(id: "PC", area: 400, min: [10, 0], max: [30, 20])])
    let t = FusionTimeline(sketches: [sketch, sketch2],
                           features: [F.Feature(type: "extrude", name: "Estrusione1", operation: "newBody", profiles: ["S1/PA"], extent: F.Extent(type: "distance", distance: 10)),
                                      F.Feature(type: "extrude", name: "Estrusione2", operation: "intersect", profiles: ["S2/PC"], extent: F.Extent(type: "distance", distance: 10))],
                           bodies: [F.Body(name: "Corpo1", volume: 2000, min: [10, 0, 0], max: [20, 20, 10])])
    let (_, report) = FusionImport.convert(t, meshes: [])
    #expect(report.skipped.isEmpty && report.editable == ["Corpo1"], "\(report.details)")

    // The bracket's round by a parameter: «raggio» drives it here too.
    var b = bracket()
    b.parameters.append(F.Parameter(name: "raggio", expression: "3 mm", value: 3, isUser: true))
    b.features[1].sizeExpression = "raggio"
    let (doc, r2) = FusionImport.convert(b, meshes: [])
    #expect(r2.editable == ["Staffa"], "\(r2.details)")
    let round = try #require(doc.features.first { if case .chamfer = $0.kind { true } else { false } })
    #expect(round.expressions["distance"] == "raggio" && round.size("distance") == 3)
    var bigger = doc
    let k = try #require(bigger.parameters.firstIndex { $0.name == "raggio" })
    bigger.parameters[k].expression = "5"
    _ = try bigger.applyParameters()
    #expect(bigger.features.contains { if case let .chamfer(c) = $0.kind { c.distance == 5 } else { false } })
    #expect(DesignEvaluator.evaluate(bigger, revision: "r").issues.isEmpty)
    // Changed by hand, the typed value wins and the expression goes (as for a height).
    var typed = doc
    let i = try #require(typed.features.firstIndex { $0.id == round.id })
    typed.features[i].setSize("distance", 4)
    #expect(typed.dropStaleExpressions() && typed.features[i].expressions["distance"] == nil)
}
