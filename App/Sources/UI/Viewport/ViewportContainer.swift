import CADCore
import Observation
import SwiftUI
import simd

/// UI state of the 3D view that must survive SwiftUI updates.
@MainActor
@Observable
final class ViewportState {
    let camera = CameraController()
    var style: ViewportRenderer.DisplayStyle = .shadedEdges
    @ObservationIgnored weak var renderer: ViewportRenderer?
    @ObservationIgnored private var didInitialFit = false
    @ObservationIgnored private var projectionBeforeSketch: CameraController.Projection?
    var viewSize: CGSize = .zero

    /// Sketch mode camera: animate to the top view, orthographic; restore on exit.
    func applySketchCamera(_ entering: Bool, plane: SketchPlane = .xy, focus: Vec3? = nil) {
        if entering {
            projectionBeforeSketch = camera.projection
            camera.projection = .orthographic
            if plane.isXY { camera.show(.top, bounds: nil) } else { camera.look(at: plane, target: focus) }
        } else {
            camera.projection = projectionBeforeSketch ?? .perspective
            camera.show(.home, bounds: renderer?.sceneBounds)
        }
        redraw()
    }

    /// Millimetres per screen point at the orbit target (for snap radii).
    var mmPerPoint: Double {
        let h = max(Double(viewSize.height), 1)
        return 2 * Double(camera.pose.distance) * tan(Double(camera.fovY) / 2) / h
    }

    /// Set by the Metal view: restarts the render loop so camera animations play.
    @ObservationIgnored var redraw: () -> Void = {}

    func home() { camera.show(.home, bounds: renderer?.sceneBounds); redraw() }
    func fit() { camera.fit(renderer?.sceneBounds); redraw() }

    // MARK: Faces and edges (stable kernel IDs, T76)

    /// While a command preview replaces the geometry on screen, picking and highlights keep
    /// using the real design (the edges being chamfered stay clickable).
    @ObservationIgnored private var reference: (revision: String, bodies: [Feature.ID: ViewportRenderer.Body])?

    func setReference(_ snapshot: DesignSnapshot?, features: [Feature]) {
        guard let snapshot else { reference = nil; return }
        guard reference?.revision != snapshot.revision else { return }
        var map: [Feature.ID: ViewportRenderer.Body] = [:]
        for b in snapshot.bodies {
            guard let f = features.first(where: { $0.id == b.bodyID }), var lo = b.positions.first else { continue }
            var hi = lo
            for p in b.positions {
                lo = Vec3(min(lo.x, p.x), min(lo.y, p.y), min(lo.z, p.z)); hi = Vec3(max(hi.x, p.x), max(hi.y, p.y), max(hi.z, p.z))
            }
            map[f.id] = ViewportRenderer.Body(feature: f, snapshot: b, triangles: nil, triangleVertexCount: 0,
                                             edges: nil, edgeVertexCount: 0, bounds: BoundingBox(min: lo, max: hi))
        }
        reference = (snapshot.revision, map)
    }

    var pickableBodies: [ViewportRenderer.Body] {
        reference.map { Array($0.bodies.values) } ?? renderer?.visibleBodies ?? []
    }

    /// Screen point (points, top-left origin) of a world position; nil when behind the camera.
    func screenPoint(_ p: Vec3) -> CGPoint? {
        let size = viewSize
        guard size.width > 0, size.height > 0 else { return nil }
        let proj: simd_float4x4 = camera.projectionMatrix(aspect: Float(size.width / size.height))
        let m: simd_float4x4 = simd_mul(proj, camera.viewMatrix)
        let c: SIMD4<Float> = simd_mul(m, SIMD4<Float>(Float(p.x), Float(p.y), Float(p.z), 1))
        guard c.w > 1e-6 else { return nil }
        let x = Double((c.x / c.w + 1) / 2), y = Double((1 - c.y / c.w) / 2)
        return CGPoint(x: x * size.width, y: y * size.height)
    }

    func pickGeo(_ ray: Ray, filter: SelectionFilter) -> GeoRef? {
        let bodies = pickableBodies
        guard !bodies.isEmpty else { return nil }
        switch filter {
        case .body: return nil
        case .face: return GeoPicking.face(ray, bodies: bodies)
        case .edge:
            // ~7 screen points at the hit distance.
            let h = Float(max(viewSize.height, 1)), tanHalf = tan(camera.fovY / 2)
            return GeoPicking.edge(ray, bodies: bodies) { [camera] d in
                let depth = camera.projection == .perspective ? max(d, 1) : camera.pose.distance
                return 7 * 2 * depth * tanHalf / h
            }
        }
    }

    /// Millimetres covered by `points` on screen at distance `d` along a pick ray.
    func screenTolerance(_ points: Double) -> (Double) -> Double {
        let h = Double(max(viewSize.height, 1)), tanHalf = Double(tan(camera.fovY / 2))
        let perspective = camera.projection == .perspective, orbit = Double(camera.pose.distance)
        return { d in points * 2 * (perspective ? max(d, 1) : orbit) * tanHalf / h }
    }

    func body(_ id: Feature.ID) -> ViewportRenderer.Body? { reference?.bodies[id] ?? renderer?.bodies[id] }

    func pick(_ ray: Ray) -> Feature.ID? {
        guard let renderer else { return nil }
        return Picking.pick(ray, in: renderer.visibleBodies)?.featureID
    }

    func fitOnce() {
        guard !didInitialFit, renderer?.sceneBounds != nil else { return }
        didInitialFit = true
        home()
    }
}

/// Viewport with its overlays: navigation bar (bottom) and hint.
struct ViewportContainer: View {
    @Environment(DesignModel.self) private var model
    @Environment(WorkspaceState.self) private var workspace
    @Environment(SketchStore.self) private var sketchStore
    @Bindable var viewport: ViewportState

    /// Viewport and its first overlays (split from `body` to keep type-checking fast).
    private var canvas: some View {
        ZStack {
            LinearGradient(colors: [Color(white: 0.30), Color(white: 0.17)], startPoint: .top, endPoint: .bottom)
                .overlay(Theme.Palette.canvas.opacity(0.0))
            metal
                // Curves drawn finer when the part is big on screen (built in the background).
                .task(id: "\(model.designRevision)#\(screenFactor)") { model.requestScreenFactor(screenFactor) }
        }
        .background(GeometryReader { g in Color.clear.onAppear { viewport.viewSize = g.size }.onChange(of: g.size) { _, s in viewport.viewSize = s } })
        .overlay(alignment: .topLeading) { sketchHUD }
        .overlay(alignment: .bottomLeading) { measureChip.padding(12) }
        .overlay(alignment: .topLeading) { manipulatorLabel }
        .overlay(alignment: .topLeading) { constraintLabels }
        .onChange(of: workspace.previewSnapshot?.revision) { _, revision in
            viewport.setReference(revision == nil ? nil : model.snapshot(), features: model.document.activeFeatures)
        }
    }

    var body: some View {
        canvas
        .overlay(alignment: .top) { sketchBanner }
        .background { sketchKeys }
        .onChange(of: workspace.viewRequest) { _, view in
            guard let view else { return }
            viewport.camera.projection = .perspective
            viewport.camera.show(view, bounds: viewport.renderer?.sceneBounds)
            viewport.redraw()
            workspace.viewRequest = nil
        }
        // A drag arrow that points at the camera (a face seen square on, as from the top) shows
        // as a dot only: the view turns to 3/4, as Estrudi already does, so it can be seen.
        .onChange(of: viewport.camera.pose, initial: true) { _, _ in
            let f = viewport.camera.forward
            workspace.viewForward = Vec3(Double(f.x), Double(f.y), Double(f.z))
        }
        .onChange(of: manipulatorAxisKey) { _, _ in
            guard let m = workspace.manipulator, workspace.viewRequest == nil else { return }
            let f = viewport.camera.forward, a = m.inward.normalized
            if abs(Double(f.x) * a.x + Double(f.y) * a.y + Double(f.z) * a.z) > 0.9 { workspace.viewRequest = .home }
        }
        .onChange(of: workspace.sketchCameraRequest) { _, request in
            guard let request else { return }
            viewport.applySketchCamera(request, plane: workspace.sketch?.sketch.plane ?? .xy, focus: workspace.sketchFocus)
            workspace.sketchCameraRequest = nil
        }
        .overlay(alignment: .bottom) { navigationBar.padding(.bottom, 12) }
        .overlay(alignment: .topTrailing) {
            ViewCube(camera: viewport.camera) { view in
                viewport.camera.show(view, bounds: viewport.renderer?.sceneBounds)
                viewport.renderer.map { _ in viewport.redraw() }
            }
            .padding(8)
        }
        .overlay(alignment: .topLeading) {
            // The panel never grows past the viewport: its fields scroll, title and OK stay in
            // reach (110 = title bar, buttons and margins around the fields).
            GeometryReader { geo in
                if let session = workspace.command {
                    CommandPanel(session: session, maxFieldsHeight: max(120, min(560, geo.size.height - 110))) { workspace.command = nil }
                        .padding(12)
                        .transition(.move(edge: .leading).combined(with: .opacity))
                        .id(session.id)
                } else if workspace.sketch == nil, !workspace.pickingSketchPlane {
                    // Not under the sketch-plane bar, which sits over the same corner.
                    Text("Trascina: orbita · ⇧ trascina / due dita: sposta · rotella / pizzica: zoom")
                        .font(.system(size: 10.5)).foregroundStyle(.white.opacity(0.55))
                        .padding(12)
                }
            }
        }
        .animation(.easeOut(duration: 0.18), value: workspace.command?.id)
        .clipped()
    }

    private var metal: some View {
    MetalViewport(features: workspace.previewSnapshot == nil ? model.document.activeFeatures : workspace.previewFeatures,
                  snapshot: displayedSnapshot,
                  // In face/edge mode only the picked face/edge is highlighted, not the whole body.
                  selection: workspace.selectionFilter == .body ? model.selection : nil,
                  hovered: workspace.hovered, style: viewport.style, camera: viewport.camera,
                  overlayLines: sketchLines,
                  highlightTriangles: geoHighlight.triangles + (workspace.sketch?.regionFill() ?? []),
                  highlightLines: geoHighlight.lines,
                  gizmos: workspace.manipulator.map { [$0.mesh(length: arrowLength)] } ?? [],
                  section: workspace.sectionPlane,
                  cursor: viewportCursor,
                  onClick: handleClick,
                  onHover: handleHover,
                  onDragBegin: dragBegin,
                  onDragMove: { ray in
                      if let sketch = workspace.sketch, sketch.dragRef != nil {
                          if let p = sketch.intersect(ray) { sketch.drag(p) }
                      } else if let j = workspace.jointDrag {
                          if let doc = j.move(ray, model: model) { workspace.requestPreview(doc); model.statusMessage = j.label }
                      } else { workspace.manipulator?.drag(ray) }
                  },
                  onDragEnd: {
                      if let sketch = workspace.sketch, sketch.dragRef != nil { sketch.endDrag() }
                      else if let j = workspace.jointDrag {
                          workspace.jointDrag = nil
                          workspace.requestPreview(nil)
                          j.commit(model: model)
                      } else { workspace.manipulator?.endDrag() }
                  },
                  onKey: handleKey,
                  onContextMenu: contextMenu,
                  onReady: { renderer in
                      viewport.renderer = renderer
                      viewport.redraw = { [weak renderer] in renderer?.requestRedraw() }
                      DispatchQueue.main.async { viewport.fitOnce() }
                  })
    }

    /// Pointer over the viewport: the crosshair only where a click places a point (drawing tools,
    /// hole centres, a plane by 3 points); the arrow wherever a click picks something (Seleziona,
    /// constraints and dimensions, trim, the face to sketch on, the areas to extrude…).
    private var viewportCursor: NSCursor? {
        if workspace.pickingSketchPlane { return workspace.planePickMode == .points ? .crosshair : nil }
        if workspace.holePlacement != nil { return .crosshair }
        if let sketch = workspace.sketch {
            guard sketch.constraintTool == nil, !sketch.pickingRegions, workspace.command == nil else { return nil }
            return sketch.placesPoints ? .crosshair : nil
        }
        return nil
    }

    /// Command preview, flat patterns (LAMIERA › Sviluppo) or the design (finer when it is big
    /// on screen, once ready).
    private var displayedSnapshot: DesignSnapshot {
        if let preview = workspace.previewSnapshot { return preview }
        if workspace.showFlat, model.hasSheetMetal { return model.flatView().snapshot }
        return model.displaySnapshot(factor: screenFactor)
    }

    /// How finely curves are drawn for the zoom: the part's size on screen decides (its facets'
    /// sagitta grows with it) — ×2 past ~900 points across, ×4 past ~2500.
    private var screenFactor: Int {
        guard let b = viewport.renderer?.sceneBounds else { return 1 }
        let across = (b.max - b.min).length / max(viewport.mmPerPoint, 1e-9)
        return across > 2500 ? 4 : across > 900 ? 2 : 1
    }

    /// Bend lines on the flat patterns: red = up, blue = down; tangents faint.
    private var flatLines: [(SIMD3<Float>, SIMD3<Float>, SIMD4<Float>)] {
        guard workspace.showFlat, workspace.previewSnapshot == nil, model.hasSheetMetal else { return [] }
        func f(_ v: Vec3) -> SIMD3<Float> { SIMD3(Float(v.x), Float(v.y), Float(v.z)) }
        return model.flatView().bends.map { a, b, direction, centre in
            let c: SIMD4<Float> = direction == .up ? SIMD4(0.95, 0.3, 0.25, 1) : SIMD4(0.25, 0.55, 1, 1)
            return (f(a), f(b), centre ? c : c * SIMD4(1, 1, 1, 0.45))
        }
    }

    // MARK: Viewport input

    private func handleClick(_ point: CGPoint, _ ray: Ray, _ mods: NSEvent.ModifierFlags) {
        if workspace.pickingSketchPlane {
            pickSketchPlane(ray)
            return
        }
        if let sketch = workspace.sketch {
            if let pick = sketch.onFacePick, workspace.command?.activeReference == "toFace" {
                if let ref = viewport.pickGeo(ray, filter: .face), case let .face(id) = ref.kind { pick(id) }
                else { model.statusMessage = "Clicca una faccia piana del pezzo." }
                return
            }
            if let pick = sketch.onAxisPick, workspace.command?.activeReference == "axis", let p = sketch.intersect(ray) {
                sketch.vertexSnap = 11 * viewport.mmPerPoint
                if let ref = sketch.pickRef(sketch.local(p), kinds: [.segment]) { pick(ref) } else { model.statusMessage = "Clicca una linea dello schizzo come asse." }
                return
            }
            if sketch.pickingRegions, let p = sketch.intersect(ray) {
                // Estrudi from SOLIDO: off this sketch's areas, an area of another visible sketch
                // (the nearest along the view) or a planar face of a body.
                if workspace.extrudeTakesFaces, !sketch.hasRegion(at: p) {
                    let eye = ray.origin
                    let others = model.document.sketches.filter { $0.id != sketch.sketch.id && $0.isVisible }.compactMap { other -> (Sketch, SIMD3<Float>, Float)? in
                        let s = SketchSession(sketch: other)
                        guard let q = s.intersect(ray), s.hasRegion(at: q) else { return nil }
                        return (other, q, simd_length(q - eye))
                    }
                    if let (other, q, _) = others.min(by: { $0.2 < $1.2 }) {
                        workspace.extrudeOtherSketch(other, at: q, model: model)
                        return
                    }
                    if let ref = viewport.pickGeo(ray, filter: .face), case let .face(id) = ref.kind,
                       model.evaluation().bodies.first(where: { $0.id == ref.feature })?.snapshot.flatPlane(of: id) != nil {
                        workspace.extrudeFace(ref, model: model)
                        return
                    }
                }
                sketch.toggleRegion(at: p)
                return
            }
            guard workspace.command == nil, let p = sketch.intersect(ray) else { return }
            sketch.vertexSnap = 11 * viewport.mmPerPoint
            sketch.click(p)
            return
        }
        if let pick = workspace.mirrorFacePick, workspace.command != nil {
            if let ref = viewport.pickGeo(ray, filter: .face), case let .face(id) = ref.kind,
               let (origin, normal) = model.evaluation().bodies.first(where: { $0.id == ref.feature })?.snapshot.flatPlane(of: id) {
                pick(origin, normal)
            } else { model.statusMessage = "Per lo specchio clicca una faccia piana del pezzo." }
            return
        }
        if let placement = workspace.holePlacement, let bodies = viewport.renderer?.visibleBodies {
            if let msg = placement.click(ray, bodies: bodies, tolerance: viewport.screenTolerance(12)), !msg.isEmpty { model.statusMessage = msg }
            return
        }
        if workspace.selectionFilter != .body {
            let multi = workspace.edgePicking || !mods.isDisjoint(with: [.shift, .command])
            if let ref = viewport.pickGeo(ray, filter: workspace.selectionFilter) {
                model.selection = ref.feature
                if multi {
                    if let i = workspace.geoSelection.firstIndex(of: ref) { workspace.geoSelection.remove(at: i) }
                    else { workspace.geoSelection.append(ref) }
                } else if workspace.geoSelection == [ref] {
                    // The selected face (or edge) clicked again: deselected.
                    workspace.geoSelection = []
                    model.selection = nil
                } else { workspace.geoSelection = [ref] }
            } else if !multi {
                workspace.geoSelection = []
                model.selection = nil
            }
            return
        }
        // Click selects the body under the cursor; empty space clears the selection.
        // TODO(R1): model.select(_:) when Codex ships it.
        model.selection = viewport.pick(ray)
    }

    /// «Schizzo»: a click on a planar face sketches on it (on a round one, on the plane tangent
    /// there); in empty space, on the XY plane. Or a plane through three points, or midway
    /// between two parallel faces.
    private func pickSketchPlane(_ ray: Ray) {
        let bodies = viewport.renderer?.visibleBodies ?? []
        let hit = Picking.pick(ray, in: bodies)
        let face = hit.flatMap { h in bodies.first { $0.feature.id == h.featureID }?.face(ofTriangle: h.triangle) }
        let point = hit.map { Vec3(Double($0.point.x), Double($0.point.y), Double($0.point.z)) }
        let view = Vec3(Double(ray.direction.x), Double(ray.direction.y), Double(ray.direction.z))
        // A built plane faces the viewer (not seen from behind, mirrored).
        func facing(_ plane: SketchPlane) -> SketchPlane {
            plane.normal.dot(view) > 0 ? SketchPlane.onFace(point: plane.origin, normal: -plane.normal) : plane
        }
        switch workspace.planePickMode {
        case .face:
            guard let face, let point else { workspace.enterSketch(); return }
            let snapshot = hit.flatMap { h in bodies.first { $0.feature.id == h.featureID }?.snapshot }
            if let (origin, normal) = snapshot?.flatPlane(of: face.id) {
                workspace.enterSketch(plane: SketchPlane.onFace(point: origin, normal: normal), focus: point)
            } else if let plane = SketchPlane.tangent(to: face.surface, at: point) {
                model.statusMessage = "Schizzo sul piano tangente alla faccia tonda nel punto cliccato"
                workspace.enterSketch(plane: plane, focus: point)
            } else {
                model.statusMessage = "Lo schizzo va su una faccia piana o tonda: scegli un'altra faccia."
            }
        case .points:
            guard let p = snappedPoint(ray, bodies: bodies) ?? point else {
                model.statusMessage = "Clicca un vertice, il centro di un foro, il punto medio di uno spigolo o una faccia."
                return
            }
            workspace.planePickPoints.append(p)
            let q = workspace.planePickPoints
            guard q.count == 3 else { return }
            guard let plane = SketchPlane.through(q[0], q[1], q[2]) else {
                model.statusMessage = "I tre punti sono allineati: scegline altri."
                workspace.planePickPoints = []
                return
            }
            workspace.enterSketch(plane: facing(plane), focus: (q[0] + q[1] + q[2]) * (1.0 / 3))
        case .midway:
            guard let face, let point,
                  let (origin, normal) = hit.flatMap({ h in bodies.first { $0.feature.id == h.featureID }?.snapshot })?.flatPlane(of: face.id) else {
                model.statusMessage = "Clicca due facce piane parallele."
                return
            }
            guard let first = workspace.planePickFace, let firstPoint = workspace.planePickPoints.first else {
                workspace.planePickFace = (origin, normal); workspace.planePickPoints = [point]
                return
            }
            guard let plane = SketchPlane.midway(first.origin, first.normal, origin, normal) else {
                model.statusMessage = "Le due facce non sono parallele: scegline un'altra."
                return
            }
            let c = (firstPoint + point) * 0.5
            workspace.enterSketch(plane: facing(plane), focus: c - plane.normal * (c - plane.origin).dot(plane.normal))
        }
    }

    /// The vertex, hole centre or edge midpoint nearest the ray, within 10 points on screen.
    private func snappedPoint(_ ray: Ray, bodies: [ViewportRenderer.Body]) -> Vec3? {
        let ro = Vec3(Double(ray.origin.x), Double(ray.origin.y), Double(ray.origin.z))
        let rd = Vec3(Double(ray.direction.x), Double(ray.direction.y), Double(ray.direction.z)).normalized
        let tolerance = viewport.screenTolerance(10)
        var best: (Vec3, Double)?
        func consider(_ p: Vec3) {
            let v = p - ro, t = v.dot(rd)
            guard t > 0 else { return }
            let score = (v - rd * t).length / tolerance(t)
            if score <= 1, score < best?.1 ?? .infinity { best = (p, score) }
        }
        for body in bodies {
            for e in body.snapshot.edges {
                let pts = e.polyline
                guard let a = pts.first, let b = pts.last else { continue }
                if pts.count > 3, (a - b).length < 1e-6 {
                    let unique = pts.dropLast()
                    consider(unique.reduce(Vec3.zero, +) * (1 / Double(unique.count)))
                    continue
                }
                consider(a); consider(b)
                if pts.count == 2 { consider((a + b) * 0.5) }
            }
        }
        return best?.0
    }

    /// Crosses on the points picked for a construction plane.
    private var planePickMarkers: [(SIMD3<Float>, SIMD3<Float>, SIMD4<Float>)] {
        guard workspace.pickingSketchPlane else { return [] }
        let size = Float(viewport.camera.pose.distance) * 0.012, colour = SIMD4<Float>(1, 0.55, 0.22, 1)
        return workspace.planePickPoints.flatMap { p -> [(SIMD3<Float>, SIMD3<Float>, SIMD4<Float>)] in
            let c = SIMD3(Float(p.x), Float(p.y), Float(p.z))
            return [SIMD3<Float>(size, 0, 0), SIMD3(0, size, 0), SIMD3(0, 0, size)].map { (c - $0, c + $0, colour) }
        }
    }

    private func dragBegin(_ ray: Ray) -> Bool {
        // Sketch points drag along whatever the constraints leave free.
        if let sketch = workspace.sketch, workspace.command == nil, let p = sketch.intersect(ray) {
            sketch.vertexSnap = 11 * viewport.mmPerPoint
            if sketch.beginDrag(p) { return true }
        }
        if let m = workspace.manipulator, m.hits(ray, length: arrowLength, tolerance: viewport.screenTolerance(10)) {
            m.beginDrag(ray, viewDirection: viewport.camera.forward)
            return true
        }
        // The selected part, if a joint lets it move: it turns or slides with the mouse (⌥: a
        // cylindrical joint slides). Anything else orbits the view.
        guard workspace.command == nil, workspace.sketch == nil, workspace.selectionFilter == .body,
              let selected = model.selection, viewport.pick(ray) == selected,
              let drag = JointDrag(body: selected, ray: ray, model: model, slide: NSEvent.modifierFlags.contains(.option)) else { return false }
        workspace.jointDrag = drag
        model.statusMessage = drag.label
        return true
    }

    /// Constraint symbols and dimension values on the sketch; a dimension opens for typing on
    /// click (and right after it is created), a symbol selects its constraint (⌫ deletes it).
    @ViewBuilder private var constraintLabels: some View {
        if let sketch = workspace.sketch {
            ForEach(sketch.annotations()) { a in
                if let p = viewport.screenPoint(Vec3(Double(a.anchor.x), Double(a.anchor.y), Double(a.anchor.z))) {
                    ConstraintLabel(annotation: a, sketch: sketch).position(x: p.x, y: p.y)
                }
            }
        }
    }

    private func handleHover(_ point: CGPoint?, _ ray: Ray?) {
        if let m = workspace.manipulator {
            let hot = ray.map { m.hits($0, length: arrowLength, tolerance: viewport.screenTolerance(10)) } ?? false
            if m.isHot != hot { m.isHot = hot }
        }
        // Choosing the face to sketch on: the one under the mouse lights up before the click.
        if workspace.pickingSketchPlane {
            let ref = workspace.planePickMode == .points ? nil : ray.flatMap { viewport.pickGeo($0, filter: .face) }
            if workspace.geoHover != ref { workspace.geoHover = ref }
            return
        }
        if let sketch = workspace.sketch {
            sketch.vertexSnap = 11 * viewport.mmPerPoint
            sketch.hover(ray.flatMap { sketch.intersect($0) }, screen: point)
            return
        }
        if let placement = workspace.holePlacement {
            placement.hover(ray, bodies: viewport.renderer?.visibleBodies ?? [], tolerance: viewport.screenTolerance(12))
            return
        }
        if workspace.selectionFilter != .body {
            let ref = ray.flatMap { viewport.pickGeo($0, filter: workspace.selectionFilter) }
            if workspace.geoHover != ref { workspace.geoHover = ref }
            if workspace.hovered != nil { workspace.hovered = nil }
            return
        }
        let id = ray.flatMap { viewport.pick($0) }
        if workspace.hovered != id { workspace.hovered = id }
    }

    /// Right click on a body: select it and offer what Fusion's marking menu does most.
    /// In empty space: view commands. Nothing while sketching or in a command.
    private func contextMenu(_ point: CGPoint, _ ray: Ray) -> NSMenu? {
        guard workspace.sketch == nil, workspace.command == nil, workspace.holePlacement == nil,
              !workspace.pickingSketchPlane, workspace.previewSnapshot == nil else { return nil }
        let menu = NSMenu()
        guard let id = viewport.pick(ray), let feature = model.document.features.first(where: { $0.id == id }) else {
            menu.addItem(ClosureMenuItem("Adatta alla vista", symbol: "arrow.up.left.and.arrow.down.right") { viewport.fit() })
            menu.addItem(ClosureMenuItem("Vista Home", symbol: "house") { workspace.viewRequest = .home })
            return menu
        }
        if workspace.selectionFilter == .body { model.selection = id }
        let title = NSMenuItem(title: feature.name, action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        menu.addItem(ClosureMenuItem("Modifica…", symbol: "slider.horizontal.3") { workspace.editFeature(id, model: model) })
        menu.addItem(ClosureMenuItem("Nascondi", symbol: "eye.slash") {
            if let i = model.document.features.firstIndex(where: { $0.id == id }) { model.document.features[i].isVisible = false }
        })
        menu.addItem(.separator())
        let delete = ClosureMenuItem("Elimina", symbol: "trash") {
            model.selection = id
            model.deleteSelected()
        }
        delete.keyEquivalent = "\u{8}"
        delete.keyEquivalentModifierMask = []
        menu.addItem(delete)
        return menu
    }

    private func handleKey(_ key: String) -> Bool {
        if let sketch = workspace.sketch, workspace.command == nil {
            if let tool = SketchSession.Tool.allCases.first(where: { $0.key == key }) {
                sketch.tool = tool; return true
            }
            if key == "e" { workspace.extrudeSketch(model: model); return true }
        }
        if key == "f" { viewport.fit(); return true }
        if key == "q", workspace.sketch == nil, workspace.command == nil { workspace.startPressPull(model: model); return true }
        if key == "e", workspace.sketch == nil, workspace.command == nil { workspace.startExtrude(model: model); return true }
        // ⌫ / ⌦ delete the selected body (sketch entities are handled by the sketch's own shortcut).
        if key == "\u{7f}" || key == "\u{f728}", workspace.sketch == nil, workspace.command == nil, model.selection != nil {
            model.deleteSelected(); return true
        }
        return false
    }

    // MARK: Drag arrow

    /// Arrow length: about 70 points on screen.
    private var arrowLength: Double { 70 * viewport.mmPerPoint }

    /// Which arrow is shown and where it points (to notice a new one or one turned).
    private var manipulatorAxisKey: String {
        guard let m = workspace.manipulator else { return "" }
        let a = m.inward.normalized
        return "\(ObjectIdentifier(m).hashValue) " + String(format: "%.2f %.2f %.2f", a.x, a.y, a.z)
    }

    /// Value next to the arrow tip, like Fusion's on-canvas input.
    @ViewBuilder private var manipulatorLabel: some View {
        if let m = workspace.manipulator, let p = viewport.screenPoint(m.tip(length: arrowLength)) {
            ManipulatorLabel(manipulator: m).offset(x: p.x + 12, y: p.y - 14)
        }
    }

    // MARK: Face / edge highlight and measurements

    private var geoHighlight: (triangles: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>, SIMD4<Float>)],
                               lines: [(SIMD3<Float>, SIMD3<Float>, SIMD4<Float>)]) {
        var tris: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>, SIMD4<Float>)] = []
        var lines: [(SIMD3<Float>, SIMD3<Float>, SIMD4<Float>)] = []
        func f(_ v: Vec3) -> SIMD3<Float> { SIMD3(Float(v.x), Float(v.y), Float(v.z)) }
        func add(_ ref: GeoRef, selected: Bool) {
            guard let body = viewport.body(ref.feature) else { return }
            let accent = Theme.Palette.bodySelected
            switch ref.kind {
            case let .face(id):
                // Well visible: a strong fill and its outline drawn thick.
                let c = SIMD4(accent, selected ? 0.72 : 0.38)
                for t in body.triangles(of: id) {
                    let (a, b, cc) = body.triangle(t)
                    tris.append((f(a), f(b), f(cc), c))
                }
                let rim = selected ? SIMD4(accent, 1) : SIMD4(accent, 0.75)
                for e in body.snapshot.edges where e.faces.contains(id) {
                    for (a, b) in zip(e.polyline, e.polyline.dropFirst()) { lines.append((f(a), f(b), rim)) }
                }
            case let .edge(id):
                guard let e = body.edge(id) else { return }
                let c = selected ? SIMD4(accent, 1) : SIMD4(accent * 0.7 + 0.3, 0.9)
                for (a, b) in zip(e.polyline, e.polyline.dropFirst()) { lines.append((f(a), f(b), c)) }
            }
        }
        for ref in workspace.geoSelection { add(ref, selected: true) }
        if let h = workspace.geoHover, !workspace.geoSelection.contains(h) { add(h, selected: false) }
        return (tris, lines)
    }

    /// Measurements of the face/edge selection, from the kernel's exact descriptions.
    @ViewBuilder private var measureChip: some View {
        if workspace.sketch == nil, !workspace.geoSelection.isEmpty {
            let faces = workspace.geoSelection.compactMap { ref -> FaceInfo? in
                if case let .face(id) = ref.kind { viewport.body(ref.feature)?.face(id) } else { nil }
            }
            // Areas on the true surfaces once computed for this revision (≈ the facets' meanwhile).
            let exactAreas = workspace.geoSelection.compactMap { ref -> Double? in
                if case let .face(id) = ref.kind { model.exactArea(of: id, in: ref.feature) } else { nil }
            }
            let exact = exactAreas.count == faces.count
            let areas = exact ? exactAreas : faces.map(\.area)
            let areaText = { (a: Double) in (exact ? "" : "≈ ") + "\(fmt(a)) mm²" }
            let edges = workspace.geoSelection.compactMap { ref -> EdgeInfo? in
                if case let .edge(id) = ref.kind { viewport.body(ref.feature)?.edge(id) } else { nil }
            }
            VStack(alignment: .leading, spacing: 3) {
                if faces.count == 1, let face = faces.first {
                    switch face.surface {
                    case let .plane(_, n):
                        Text("Faccia piana").font(.system(size: 11, weight: .semibold))
                        Text("Area \(areaText(areas[0]))")
                        Text("Normale \(fmt(n.x)) · \(fmt(n.y)) · \(fmt(n.z))")
                    case let .cone(_, _, half):
                        Text("Faccia conica (svasatura)").font(.system(size: 11, weight: .semibold))
                        Text("Angolo \(fmt(2 * half * 180 / .pi))°")
                        Text("Area \(areaText(areas[0]))")
                    case .freeform:
                        Text("Superficie importata").font(.system(size: 11, weight: .semibold))
                        Text("Area \(areaText(areas[0]))")
                    case let .sphere(_, r):
                        Text("Faccia sferica (angolo raccordato)").font(.system(size: 11, weight: .semibold))
                        Text("Raggio \(fmt(r)) mm")
                        Text("Area \(areaText(areas[0]))")
                    case let .torus(_, _, _, minor):
                        Text("Faccia tonda (raccordo)").font(.system(size: 11, weight: .semibold))
                        Text("Raggio \(fmt(minor)) mm")
                        Text("Area \(areaText(areas[0]))")
                    case let .cylinder(_, axis, r):
                        Text("Faccia cilindrica").font(.system(size: 11, weight: .semibold))
                        Text("Ø \(fmt(2 * r)) mm · R \(fmt(r)) mm")
                        Text("Asse \(fmt(axis.x)) · \(fmt(axis.y)) · \(fmt(axis.z))")
                        Text("Area \(areaText(areas[0]))")
                    }
                } else if faces.count > 1 {
                    Text("\(faces.count) facce").font(.system(size: 11, weight: .semibold))
                    Text("Area totale \(areaText(areas.reduce(0, +)))")
                    if faces.count == 2, case let .plane(o1, n1) = faces[0].surface, case let .plane(o2, n2) = faces[1].surface {
                        let ang = acos(max(-1, min(1, n1.dot(n2)))) * 180 / .pi
                        Text("Angolo tra le facce \(fmt(ang))°")
                        if abs(abs(n1.dot(n2)) - 1) < 1e-6 {
                            Text("Distanza tra i piani \(fmt(abs((o2 - o1).dot(n1)))) mm")
                        }
                    }
                }
                if edges.count == 1, let e = edges.first {
                    if let c = Measure.circle(of: e) {
                        Text("Bordo tondo").font(.system(size: 11, weight: .semibold))
                        Text("Ø \(fmt(c.diameter)) mm · R \(fmt(c.diameter / 2)) mm")
                        Text("Centro \(fmt(c.centre.x)) · \(fmt(c.centre.y)) · \(fmt(c.centre.z))")
                    } else {
                        Text("Spigolo").font(.system(size: 11, weight: .semibold))
                    }
                    Text("Lunghezza \(fmt(Measure.length(of: e))) mm")
                } else if edges.count > 1 {
                    Text("\(edges.count) spigoli").font(.system(size: 11, weight: .semibold))
                    Text("Lunghezza totale \(fmt(edges.reduce(0) { $0 + Measure.length(of: $1) })) mm")
                }
                // Two picks (faces or edges, also on different bodies): the shortest distance.
                if workspace.geoSelection.count == 2 {
                    let shapes = workspace.geoSelection.compactMap { ref -> Measure.Shape? in
                        guard let body = viewport.body(ref.feature) else { return nil }
                        switch ref.kind {
                        case let .face(id): return Measure.shape(face: id, in: body.snapshot)
                        case let .edge(id): return body.snapshot.edges.first { $0.id == id }.map(Measure.shape(edge:))
                        }
                    }
                    if shapes.count == 2, let d = Measure.distance(shapes[0], shapes[1]) {
                        let delta = d.to - d.from
                        Text("Distanza minima \(fmt(d.distance)) mm").font(.system(size: 11, weight: .semibold))
                        Text("ΔX \(fmt(abs(delta.x))) · ΔY \(fmt(abs(delta.y))) · ΔZ \(fmt(abs(delta.z)))")
                    }
                }
                Text("Clic: un'altra faccia · di nuovo: deseleziona · ⇧/⌘ clic: aggiungi · Esc").foregroundStyle(Theme.Palette.textSecondary)
            }
            .font(.system(size: 11).monospacedDigit())
            .padding(.horizontal, 8).padding(.vertical, 6)
            .overlayChip()
            .task(id: "\(model.designRevision)/\(faces.isEmpty)") { if !faces.isEmpty { model.requestExactVolumes() } }
        }
    }

    // MARK: Sketch overlays

    private var sketchLines: [(SIMD3<Float>, SIMD3<Float>, SIMD4<Float>)] {
        savedSketchLines + flatLines + planePickMarkers + (workspace.holePlacement?.overlay() ?? []) + (workspace.manipulator?.overlay() ?? []) + (workspace.sketch?.overlay(sketchColor: SIMD4(0.35, 0.69, 1, 1),
                                  selectedColor: SIMD4(1, 0.55, 0.22, 1),
                                  previewColor: SIMD4(1, 0.55, 0.22, 0.8)) ?? [])
            + (workspace.sketch?.dimensionLines(color: SIMD4(0.85, 0.88, 0.92, 0.7)) ?? [])
    }

    /// Visible saved sketches, faint, on their plane.
    private var savedSketchLines: [(SIMD3<Float>, SIMD3<Float>, SIMD4<Float>)] {
        let editing = workspace.sketch?.sketch.id
        let color = SIMD4<Float>(0.35, 0.69, 1, 0.45)
        var out: [(SIMD3<Float>, SIMD3<Float>, SIMD4<Float>)] = []
        for sk in sketchStore.sketches where sk.isVisible && sk.id != editing {
            for shape in sk.shapes {
                if case let .polyline(p, _) = shape.kind, p.count == 1 {
                    // A sketch point: a cross in its plane, a constant size on screen.
                    let q = p[0], r = 5 * viewport.mmPerPoint
                    func w(_ v: Vec2) -> SIMD3<Float> { let x = sk.plane.world(v); return SIMD3(Float(x.x), Float(x.y), Float(x.z) + 0.02) }
                    let strong = SIMD4<Float>(0.35, 0.69, 1, 0.95)
                    out.append((w(Vec2(q.x - r, q.y)), w(Vec2(q.x + r, q.y)), strong))
                    out.append((w(Vec2(q.x, q.y - r)), w(Vec2(q.x, q.y + r)), strong))
                    continue
                }
                let pts = shape.outline.map { sk.plane.world($0) }.map { SIMD3(Float($0.x), Float($0.y), Float($0.z) + 0.02) }
                guard pts.count >= 2 else { continue }
                for i in 0..<(shape.isClosed ? pts.count : pts.count - 1) {
                    out.append((pts[i], pts[(i + 1) % pts.count], shape.isConstruction ? color * SIMD4(1, 1, 1, 0.5) : color))
                }
            }
        }
        return out
    }

    /// Live measurement next to the cursor.
    @ViewBuilder private var sketchHUD: some View {
        if let sketch = workspace.sketch, workspace.command == nil,
           let text = sketch.liveMeasure, let p = sketch.cursorScreen {
            Text(text)
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 6).padding(.vertical, 3)
                .background(Theme.Palette.sketch.opacity(0.9), in: RoundedRectangle(cornerRadius: 4))
                .offset(x: p.x + 14, y: p.y + 14)
                .allowsHitTesting(false)
        }
    }

    /// "SCHIZZO" / "FORO" banner with the current hint.
    @ViewBuilder private var sketchBanner: some View {
        if let placement = workspace.holePlacement {
            HStack(spacing: 8) {
                Label("FORO", systemImage: "circle.circle").font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Theme.Palette.danger)
                Text(placement.centers.isEmpty ? "Clicca su una faccia piana per posizionare il centro"
                     : "\(placement.centers.count) centr\(placement.centers.count == 1 ? "o" : "i") · clicca per aggiungerne altri")
                    .font(.system(size: 11)).foregroundStyle(Theme.Palette.textSecondary)
                if let snap = placement.hover?.snap {
                    Label(snap, systemImage: "scope").font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color(red: 0.3, green: 0.9, blue: 0.45))
                }
                if !placement.centers.isEmpty {
                    Button("Togli ultimo") { placement.removeLast() }
                        .controlSize(.small)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .overlayChip()
            .padding(.top, 10)
        }
        if workspace.pickingSketchPlane {
            // One line when there is room, two in a narrow window.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { planePickerTitle; planePickerControls }
                VStack(alignment: .leading, spacing: 6) { planePickerTitle; HStack(spacing: 8) { planePickerControls } }
                // The smallest window (both side panels open): one group per row, nothing squeezed.
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) { planePickerHead }
                    planePickerHintText.fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) { planePickerPlanes; Spacer(minLength: 0); planePickerCancel }
                    HStack(spacing: 8) { planePickerOffset }
                    HStack(spacing: 8) { planePickerTilt }
                }
                .frame(width: 262)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .overlayChip()
            .padding(.top, 10)
            .padding(.horizontal, 120)   // clear of the ViewCube
        }
        if let sketch = workspace.sketch, workspace.command == nil {
            HStack(spacing: 8) {
                Label("SCHIZZO · " + (sketch.sketch.plane.isXY ? "piano XY" : (sketch.sketch.plane == .xz ? "piano XZ" : (sketch.sketch.plane == .yz ? "piano YZ" : "su faccia"))),
                      systemImage: "pencil.and.outline")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Theme.Palette.sketch)
                // The hint gives way first (the button must stay reachable).
                if let notice = sketch.notice {
                    Label(notice, systemImage: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(.orange)
                        .lineLimit(1).truncationMode(.tail)
                } else {
                    Text(sketch.constraintTool?.hint ?? sketch.tool.hint).font(.system(size: 11)).foregroundStyle(Theme.Palette.textSecondary)
                        .lineLimit(1).truncationMode(.tail)
                }
                if !sketch.sketch.constraints.isEmpty {
                    Text(sketch.freedom == 0 ? "Vincolato" : (sketch.freedom == 1 ? "1 grado libero" : "\(sketch.freedom) gradi liberi"))
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(sketch.freedom == 0 ? Color.white.opacity(0.2) : Theme.Palette.sketch.opacity(0.25)))
                        .help("Gradi di libertà rimasti: 0 = lo schizzo è completamente definito da vincoli e quote")
                }
                Button("Termina") { workspace.exitSketch() }.controlSize(.small)
                    .fixedSize().layoutPriority(1)
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .overlayChip()
            .padding(.top, 10)
            .padding(.horizontal, 120)   // clear of the ViewCube
        }
    }

    @ViewBuilder private var planePickerTitle: some View {
        HStack(spacing: 8) { planePickerHead; planePickerHintText }
    }

    /// «SCHIZZO» and how the plane is picked.
    @ViewBuilder private var planePickerHead: some View {
        Label("SCHIZZO", systemImage: "pencil.and.outline").font(.system(size: 11, weight: .bold))
            .foregroundStyle(Theme.Palette.sketch)
        Picker("", selection: Binding(get: { workspace.planePickMode }, set: { workspace.planePickMode = $0; workspace.planePickPoints = []; workspace.planePickFace = nil })) {
            ForEach(WorkspaceState.PlanePickMode.allCases) { Text($0.rawValue).tag($0) }
        }
        .labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(width: 170)
        .help("Faccia: piana, o tonda (piano tangente nel punto) · 3 punti: vertici, centri dei fori, punti medi · Medio: tra due facce parallele")
    }

    private var planePickerHintText: some View {
        Text(planePickHint).font(.system(size: 11)).foregroundStyle(Theme.Palette.textSecondary)
    }

    private var planePickHint: String {
        switch workspace.planePickMode {
        case .face: "Clicca una faccia, oppure"
        case .points: "Clicca 3 punti (\(workspace.planePickPoints.count)/3), poi"
        case .midway: "Clicca 2 facce parallele (\(workspace.planePickFace == nil ? 0 : 1)/2), poi"
        }
    }

    @ViewBuilder private var planePickerControls: some View {
        planePickerPlanes; planePickerOffset; planePickerTilt; planePickerCancel
    }

    /// The three base planes.
    @ViewBuilder private var planePickerPlanes: some View {
        Button("XY") { workspace.enterSketch(plane: .xy) }.controlSize(.small).help("Piano di base (vista dall'alto)")
        Button("XZ") { workspace.enterSketch(plane: .xz) }.controlSize(.small).help("Piano frontale (vista di fronte)")
        Button("YZ") { workspace.enterSketch(plane: .yz) }.controlSize(.small).help("Piano laterale (vista da destra)")
    }

    /// Construction plane: the picked one moved along its normal.
    @ViewBuilder private var planePickerOffset: some View {
        Text("Sfalsa").font(.system(size: 11)).foregroundStyle(Theme.Palette.textSecondary)
        TextField("0", value: Binding(get: { workspace.sketchPlaneOffset }, set: { workspace.sketchPlaneOffset = $0 }),
                  format: .number.precision(.fractionLength(0...2)))
            .frame(width: 54).multilineTextAlignment(.trailing).font(.system(size: 11).monospacedDigit())
            .help("Piano di costruzione: sposta il piano scelto lungo la sua normale (mm)")
        Text("mm").font(.system(size: 11)).foregroundStyle(Theme.Palette.textSecondary)
    }

    /// Inclined plane: the picked one turned about its X or Y.
    @ViewBuilder private var planePickerTilt: some View {
        Text("Inclina").font(.system(size: 11)).foregroundStyle(Theme.Palette.textSecondary)
        TextField("0", value: Binding(get: { workspace.sketchPlaneTilt }, set: { workspace.sketchPlaneTilt = max(-180, min(180, $0)) }),
                  format: .number.precision(.fractionLength(0...2)))
            .frame(width: 46).multilineTextAlignment(.trailing).font(.system(size: 11).monospacedDigit())
            .help("Piano inclinato: ruota il piano scelto di questi gradi attorno al suo asse X o Y (poi lo sfalsa)")
        Picker("", selection: Binding(get: { workspace.sketchPlaneTiltAboutX }, set: { workspace.sketchPlaneTiltAboutX = $0 })) {
            Text("° su X").tag(true)
            Text("° su Y").tag(false)
        }
        .labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(width: 110)
    }

    private var planePickerCancel: some View {
        Button("Annulla") { workspace.pickingSketchPlane = false }.controlSize(.small)
    }

    /// Keyboard shortcuts active only while sketching and no command panel is open.
    @ViewBuilder private var sketchKeys: some View {
        if workspace.sketch == nil, workspace.command == nil, !workspace.geoSelection.isEmpty {
            Button("") { workspace.geoSelection = [] }.keyboardShortcut(.cancelAction)
                .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
        if let sketch = workspace.sketch, workspace.command == nil {
            ZStack {
                Button("") { if !sketch.cancel() { workspace.exitSketch() } }.keyboardShortcut(.cancelAction)
                Button("") { sketch.finish() }.keyboardShortcut(.defaultAction)
                Button("") { sketch.deleteSelection() }.keyboardShortcut(.delete, modifiers: [])
            }
            .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        }
    }

    private var navigationBar: some View {
        HStack(spacing: 2) {
            ForEach(SelectionFilter.allCases) { filter in
                Button { workspace.selectionFilter = filter } label: { Label(filter.rawValue, systemImage: filter.symbol) }
                    .buttonStyle(IconButtonStyle(isActive: workspace.selectionFilter == filter))
                    .help("Seleziona: \(filter.rawValue.lowercased())")
                    .disabled(workspace.sketch != nil)
            }
            Divider().frame(height: 16).padding(.horizontal, 3)
            Button { viewport.home() } label: { Label("Home", systemImage: "house") }
                .help("Vista iniziale (Home)")
            Button { viewport.fit() } label: { Label("Adatta", systemImage: "arrow.up.left.and.down.right.magnifyingglass") }
                .help("Adatta alla finestra (F con il viewport attivo)")
            Divider().frame(height: 16).padding(.horizontal, 3)
            Button {
                viewport.camera.projection = viewport.camera.projection == .perspective ? .orthographic : .perspective
            } label: {
                Label("Proiezione", systemImage: viewport.camera.projection == .perspective ? "perspective" : "square.on.square.dashed")
            }
            .help(viewport.camera.projection == .perspective ? "Prospettiva — passa a ortogonale" : "Ortogonale — passa a prospettiva")
            Menu {
                Picker("Stile", selection: $viewport.style) {
                    ForEach(ViewportRenderer.DisplayStyle.allCases) { s in
                        Label(s.rawValue, systemImage: s.symbol).tag(s)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                Image(systemName: viewport.style.symbol)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 26)
            .help("Stile di visualizzazione")
            Menu {
                Button("Nessuna sezione") { workspace.sectionAxis = nil }
                ForEach(0..<3, id: \.self) { axis in
                    Button("Piano in squadro a \(["X", "Y", "Z"][axis])") { startSection(axis) }
                }
                Divider()
                Button("Tieni l'altra metà") { workspace.sectionFlip.toggle() }.disabled(workspace.sectionAxis == nil)
            } label: {
                Image(systemName: "scissors")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .frame(width: 26)
            .help("Sezione: taglia la vista con un piano per guardare dentro al pezzo (non cambia il modello)")
            if let axis = workspace.sectionAxis {
                let range = sectionRange(axis)
                Slider(value: Binding(get: { min(max(workspace.sectionOffset, range.lowerBound), range.upperBound) },
                                      set: { workspace.sectionOffset = $0 }), in: range)
                    .frame(width: 130).controlSize(.small)
                Text("\(["X", "Y", "Z"][axis]) \(String(format: "%.1f", workspace.sectionOffset)) mm")
                    .font(.system(size: 10.5).monospacedDigit()).foregroundStyle(Theme.Palette.textSecondary)
                    .frame(width: 70, alignment: .leading)
                Button { workspace.sectionAxis = nil } label: { Label("Chiudi sezione", systemImage: "xmark") }
                    .help("Togli la sezione")
            }
        }
        .buttonStyle(IconButtonStyle())
        .overlayChip()
    }

    /// Where the section plane can go along an axis: across the visible bodies.
    private func sectionRange(_ axis: Int) -> ClosedRange<Double> {
        guard let b = viewport.renderer?.sceneBounds else { return -100...100 }
        let lo = [b.min.x, b.min.y, b.min.z][axis], hi = [b.max.x, b.max.y, b.max.z][axis]
        return hi - lo > 1e-6 ? lo...hi : (lo - 1)...(hi + 1)
    }

    /// A new section through the middle of the parts.
    private func startSection(_ axis: Int) {
        let r = sectionRange(axis)
        workspace.sectionAxis = axis
        workspace.sectionOffset = (r.lowerBound + r.upperBound) / 2
    }
}


extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

/// Value next to a drag arrow's tip, like Fusion's on-canvas input: click it to type the value
/// (Invio conferma, Esc annulla).
private struct ManipulatorLabel: View {
    let manipulator: DistanceManipulator
    @State private var editing = false
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        let m = manipulator
        let active = m.isDragging || m.isHot || editing
        HStack(spacing: 4) {
            Text(m.label).font(.system(size: 10, weight: .bold)).opacity(0.8)
            if editing {
                TextField("", text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .multilineTextAlignment(.trailing)
                    .frame(width: 52)
                    .focused($focused)
                    .onSubmit { commit() }
                    .onExitCommand { editing = false }
                    .onChange(of: focused) { _, isFocused in if !isFocused, editing { commit() } }
            } else {
                Text(Self.format(m.value)).font(.system(size: 12, weight: .semibold).monospacedDigit())
            }
            Text(m.unit).font(.system(size: 10, weight: .medium)).opacity(0.8)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 9).padding(.vertical, 4)
        .background(Capsule().fill(active ? Color(red: 1, green: 0.6, blue: 0.12) : Color(red: 0.16, green: 0.52, blue: 1)))
        .overlay(Capsule().strokeBorder(.white.opacity(0.35), lineWidth: 1))
        .shadow(color: .black.opacity(0.35), radius: 4, y: 2)
        .fixedSize()
        .contentShape(Capsule())
        .onTapGesture {
            guard !editing else { return }
            text = Self.format(m.value)
            editing = true
            DispatchQueue.main.async { focused = true }
        }
        .help("Clicca per scrivere il valore")
        .animation(.easeOut(duration: 0.12), value: active)
    }

    private func commit() {
        editing = false
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
            .replacingOccurrences(of: "mm", with: "").replacingOccurrences(of: "°", with: "").trimmingCharacters(in: .whitespaces)
        guard let v = Double(clean), v.isFinite else { return }
        let m = manipulator
        let next = min(max(v, m.range.lowerBound), m.range.upperBound)
        guard next != m.value else { return }
        m.value = next
        m.onChange(next)
    }

    static func format(_ v: Double) -> String {
        String(format: v == v.rounded() ? "%.0f" : (v * 10 == (v * 10).rounded() ? "%.1f" : "%.2f"), v).replacingOccurrences(of: ".", with: ",")
    }
}

/// One constraint symbol or dimension value on the sketch canvas.
private struct ConstraintLabel: View {
    let annotation: SketchSession.Annotation
    let sketch: SketchSession
    @State private var text = ""
    @FocusState private var focused: Bool

    private var editing: Bool { sketch.editingDimension == annotation.id }
    private var selected: Bool { sketch.selectedConstraint == annotation.id }

    var body: some View {
        Group {
            if annotation.isDimension {
                if editing {
                    TextField("", text: $text)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                        .multilineTextAlignment(.center)
                        .frame(width: max(56, CGFloat(text.count) * 7.5))
                        .focused($focused)
                        .onAppear {
                            text = annotation.expression ?? annotation.value.map { String(format: "%g", $0).replacingOccurrences(of: ".", with: ",") } ?? ""
                            DispatchQueue.main.async { focused = true }
                        }
                        .onSubmit { commit() }
                        .onExitCommand { sketch.editingDimension = nil }
                        .onChange(of: focused) { _, f in if !f, editing { commit() } }
                } else {
                    Text(annotation.text).font(.system(size: 11, weight: .semibold).monospacedDigit())
                }
            } else {
                Text(annotation.text).font(.system(size: 10.5, weight: .bold))
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, annotation.isDimension ? 6 : 4).padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 4).fill(
            selected || editing ? Color(red: 1, green: 0.55, blue: 0.22) :
                (annotation.isDimension ? Color(white: 0.18).opacity(0.92) : Theme.Palette.sketch.opacity(0.85))))
        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(.white.opacity(0.25)))
        .fixedSize()
        .contentShape(Rectangle())
        .onTapGesture {
            if annotation.isDimension { sketch.editingDimension = annotation.id } else { sketch.selectedConstraint = annotation.id; sketch.selection = nil }
        }
        .help(annotation.isDimension ? "Clicca per cambiare il valore" : "Clicca per selezionare il vincolo (⌫ lo elimina)")
    }

    private func commit() {
        sketch.editingDimension = nil
        sketch.setDimension(annotation.id, text: text)
    }
}
