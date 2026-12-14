import Foundation
import Testing
@testable import CADCore

private func body(_ doc: CADDocument) -> DesignEvaluator.Body { DesignEvaluator.evaluate(doc, revision: "r").bodies[0] }

private func face(_ b: DesignEvaluator.Body, normal n: Vec3) -> FaceID {
    b.snapshot.faces.first { f in PressPull.frame(of: f.id, in: b.snapshot).map { ($0.normal - n).length < 1e-6 && $0.isPlanar } ?? false }!.id
}

@Test func pullingTheTopOfARingRaisesIt() throws {
    let ring = Feature(name: "Anello", kind: .extrude(profile: .circle(radius: 19), height: 10), holes: [.circle(radius: 5)])
    let doc = CADDocument(features: [ring])
    let b = body(doc)
    let v0 = b.mesh.volume
    let top = face(b, normal: Vec3(0, 0, 1))
    let plan = try #require(PressPull.plan(face: top, in: b.snapshot, document: doc))
    #expect(plan == .height(featureID: ring.id, normal: Vec3(0, 0, 1), shift: false))
    let (raised, id) = try PressPull.apply(plan, distance: 5, to: doc)
    #expect(id == ring.id && raised.features.count == 1 && raised.features[0].holes.count == 1)
    #expect(abs(body(raised).mesh.volume - v0 * 1.5) < 1e-6)
    // The bottom face moves down: taller, and the feature shifts.
    let bottom = face(b, normal: Vec3(0, 0, -1))
    let down = try #require(PressPull.plan(face: bottom, in: b.snapshot, document: doc))
    let (lowered, _) = try PressPull.apply(down, distance: 3, to: doc)
    let lb = body(lowered).mesh.bounds!
    #expect(abs(lb.min.z + 3) < 1e-9 && abs(lb.max.z - 10) < 1e-9)
    // Pushing it in by more than its height is refused.
    #expect(throws: KernelError.self) { try PressPull.apply(plan, distance: -12, to: doc) }
}

@Test func pullingASideFaceExtrudesIt() throws {
    let box = Feature(name: "Base", kind: .box(width: 40, depth: 30, height: 10))
    let doc = CADDocument(features: [box])
    let b = body(doc)
    let side = face(b, normal: Vec3(1, 0, 0))
    let plan = try #require(PressPull.plan(face: side, in: b.snapshot, document: doc))
    guard case let .offset(profile, holes, _) = plan else { Issue.record("side face is an offset"); return }
    #expect(holes.isEmpty && abs(profile.area - 300) < 1e-9)
    let (longer, _) = try PressPull.apply(plan, distance: 5, to: doc)
    let lb = DesignEvaluator.evaluate(longer, revision: "r")
    #expect(lb.issues.isEmpty && lb.bodies.count == 1 && abs(lb.bodies[0].mesh.volume - 12000 - 1500) < 1e-6)
    #expect(abs(lb.bodies[0].mesh.bounds!.max.x - 25) < 1e-9)
    let (shorter, _) = try PressPull.apply(plan, distance: -4, to: doc)
    #expect(abs(body(shorter).mesh.volume - (12000 - 1200)) < 1e-6)
    // Top of a box and of a cylinder: height.
    let top = face(b, normal: Vec3(0, 0, 1))
    #expect(PressPull.plan(face: top, in: b.snapshot, document: doc) == .height(featureID: box.id, normal: Vec3(0, 0, 1), shift: false))
    let cyl = Feature(name: "C", kind: .cylinder(radius: 5, height: 8))
    let cdoc = CADDocument(features: [cyl])
    let cb = body(cdoc)
    #expect(PressPull.plan(face: face(cb, normal: Vec3(0, 0, 1)), in: cb.snapshot, document: cdoc) != nil)
    // The whole curved wall changes the diameter (T136); a piece of a cylinder (the quarter
    // round of a rounded edge) cannot be pressed or pulled.
    let wall = cb.snapshot.faces.first { if case .cylinder = $0.surface { true } else { false } }!.id
    if case .cylinder? = PressPull.plan(face: wall, in: cb.snapshot, document: cdoc) {} else { Issue.record("the wall of a cylinder is a diameter change") }
    let edge = try #require(b.snapshot.edges.first { $0.faces.contains(top) })
    let rounded = CADDocument(features: [box, Feature(name: "R", kind: .chamfer(ChamferSpec(edges: [EdgeRef(faces: edge.faces, point: (edge.polyline.first! + edge.polyline.last!) * 0.5)],
                                                                                            profile: .round, distance: 2)))])
    let rb = body(rounded)
    let quarter = try #require(rb.snapshot.faces.first { if case .cylinder = $0.surface { true } else { false } }?.id)
    #expect(PressPull.plan(face: quarter, in: rb.snapshot, document: rounded) == nil)
}

@Test func severalFacesMoveTogether() throws {
    // Top and bottom of one box: 2 mm each way → 4 mm taller; plus a side face extruded.
    let box = Feature(name: "Base", kind: .box(width: 40, depth: 30, height: 10))
    let doc = CADDocument(features: [box])
    let b = body(doc)
    let plans = [Vec3(0, 0, 1), Vec3(0, 0, -1), Vec3(1, 0, 0)].compactMap { PressPull.plan(face: face(b, normal: $0), in: b.snapshot, document: doc) }
    #expect(plans.count == 3)
    let (moved, ids) = try PressPull.apply(plans, distance: 2, to: doc)
    #expect(ids.count == 2 && ids[0] == box.id)
    let r = DesignEvaluator.evaluate(moved, revision: "r")
    #expect(r.issues.isEmpty && r.bodies.count == 1)
    let bb = r.bodies[0].mesh.bounds!
    #expect(abs(bb.min.z + 2) < 1e-9 && abs(bb.max.z - 12) < 1e-9 && abs(bb.max.x - 22) < 1e-9)
    #expect(abs(r.bodies[0].mesh.volume - (40 * 30 * 14 + 2 * 30 * 10)) < 1e-6)
}

@Test func sideFacePulledWithTheTopTakesTheNewHeight() throws {
    let box = Feature(name: "Base", kind: .box(width: 40, depth: 30, height: 5))
    let doc = CADDocument(features: [box])
    let b = body(doc)
    let (moved, _) = try PressPull.move(faces: [face(b, normal: Vec3(0, 0, 1)), face(b, normal: Vec3(1, 0, 0))], distance: 3, in: doc)
    let r = DesignEvaluator.evaluate(moved, revision: "r")
    #expect(r.issues.isEmpty && r.bodies.count == 1)
    // One block 43 × 30 × 8: the extension is as tall as the raised part.
    #expect(abs(r.bodies[0].mesh.volume - 43 * 30 * 8) < 1e-6)
}

private func cylinderFace(_ b: DesignEvaluator.Body, radius r: Double) -> FaceID? {
    b.snapshot.faces.first { f in if case let .cylinder(_, _, fr) = f.surface { abs(fr - r) < 1e-6 } else { false } }?.id
}

@Test func pullingTheWallOfAPinChangesItsDiameter() throws {
    let pin = Feature(name: "Perno", kind: .cylinder(radius: 10, height: 20))
    let doc = CADDocument(features: [pin])
    let b = body(doc)
    let wall = try #require(cylinderFace(b, radius: 10))
    let plan = try #require(PressPull.plan(face: wall, in: b.snapshot, document: doc))
    guard case let .cylinder(_, axis, r, from, to, convex, _, _, _, _) = plan else { Issue.record("the wall of a pin is a cylinder plan"); return }
    #expect(convex && abs(r - 10) < 1e-9 && abs(abs(axis.z) - 1) < 1e-9 && abs(to - from - 20) < 1e-6)
    // Pulled 2 mm: Ø24, as tall as before, one body, a true Ø24 wall.
    let (wider, _) = try PressPull.apply(plan, distance: 2, to: doc)
    let (bw, iw) = DesignEvaluator.evaluate(wider, revision: "w")
    #expect(iw.isEmpty && bw.count == 1, "\(iw)")
    let box = try #require(bw[0].mesh.bounds)
    #expect(abs(box.size.x - 24) < 0.05 && abs(box.size.z - 20) < 1e-6)
    #expect(abs(bw[0].mesh.volume - .pi * 144 * 20) < 0.01 * .pi * 144 * 20)
    #expect(cylinderFace(bw[0], radius: 12) != nil)
    // Pushed 3 mm: Ø14.
    let (thinner, _) = try PressPull.apply(plan, distance: -3, to: doc)
    let bt = body(thinner)
    #expect(abs(bt.mesh.bounds!.size.x - 14) < 0.05 && abs(bt.mesh.bounds!.size.z - 20) < 1e-6)
    #expect(abs(bt.mesh.volume - .pi * 49 * 20) < 0.01 * .pi * 49 * 20)
    // Down to nothing: refused.
    #expect(throws: KernelError.self) { try PressPull.apply(plan, distance: -10, to: doc) }
}

@Test func pushingTheInsideOfAShellThinsTheWallOnly() throws {
    // A cup: Ø20 × 20 cylinder, shelled 2 mm with the top open (bore Ø16 from z 2 to 20).
    let pin = Feature(name: "Tazza", kind: .cylinder(radius: 10, height: 20))
    var doc = CADDocument(features: [pin])
    let top = face(body(doc), normal: Vec3(0, 0, 1))
    doc.features.append(Feature(name: "Guscio", kind: .shell(ShellSpec(body: pin.id, thickness: 2, openFaces: [top]))))
    let cup = body(doc)
    let v0 = cup.mesh.volume
    let bore = try #require(cylinderFace(cup, radius: 8))
    let plan = try #require(PressPull.plan(face: bore, in: cup.snapshot, document: doc))
    guard case let .cylinder(_, _, _, from, to, convex, _, _, cutLow, cutHigh) = plan else { Issue.record("the bore is a cylinder plan"); return }
    // Seen from the material, the bore is concave; above it is air, below it the floor.
    #expect(!convex && abs(to - from - 18) < 1e-6 && cutHigh && !cutLow)
    // Pushed into the wall 1 mm: bore Ø18, the floor and the outside as they were.
    let (thin, _) = try PressPull.apply(plan, distance: -1, to: doc)
    let (bt, it) = DesignEvaluator.evaluate(thin, revision: "t")
    #expect(it.isEmpty && bt.count == 1, "\(it)")
    #expect(abs((v0 - bt[0].mesh.volume) - .pi * (81 - 64) * 18) < 0.02 * .pi * 17 * 18)
    #expect(abs(bt[0].mesh.bounds!.size.x - 20) < 0.05 && abs(bt[0].mesh.bounds!.min.z) < 1e-6)
    #expect(cylinderFace(bt[0], radius: 9) != nil)
    // The whole bore moved, up to the rim: no step left at the top.
    #expect(!bt[0].snapshot.faces.contains { f in if case let .cylinder(_, _, fr) = f.surface { abs(fr - 8) < 1e-6 } else { false } })
    // Pulled out of the wall 1 mm: bore Ø14, the wall 3 mm.
    let (thick, _) = try PressPull.apply(plan, distance: 1, to: doc)
    #expect(abs((body(thick).mesh.volume - v0) - .pi * (64 - 49) * 18) < 0.02 * .pi * 15 * 18)
    // The arrow sits on the far side of the bore, pointing out of the material (to the axis).
    let arrow = try #require(PressPull.cylinderArrow(plan, view: Vec3(0, 1, -1)))
    #expect(arrow.point.y > 7.9 && abs(arrow.normal.y + 1) < 1e-9)
}
