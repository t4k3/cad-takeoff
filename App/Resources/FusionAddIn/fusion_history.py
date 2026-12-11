"""Reads a Fusion 360 design's history for CAD Takeoff (the `fusion` block of a .ftk).

Parameters, sketches (points, curves, constraints, dimensions with their expressions, profiles)
and features (extrusions, revolutions, fillets, chamfers, holes, shells) in millimetres and
degrees, in world coordinates (Z up), plus the finished bodies to check the rebuilt ones against.
CAD Takeoff rebuilds what it can as editable steps; a body it cannot rebuild exactly keeps the
mesh the add-in writes next to it. Every entity is read on its own: one Fusion object this code
does not know is skipped (and reported), never the whole export.
"""
import math
import traceback

CM = 10.0  # Fusion's internal length unit is the centimetre


def kind(obj):
    try:
        return obj.objectType.split("::")[-1]
    except Exception:
        return type(obj).__name__


def token(obj):
    try:
        return obj.entityToken
    except Exception:
        return str(id(obj))


class Frame:
    """Component space → world (mm), and Fusion's Y-up turned Z-up like the meshes."""

    def __init__(self, matrix=None, y_up=False):
        self.m = matrix  # adsk.core.Matrix3D or None (identity), in cm
        self.y_up = y_up

    def _apply(self, x, y, z, w):
        if self.m is not None:
            a = self.m.asArray()
            x, y, z = (a[0] * x + a[1] * y + a[2] * z + a[3] * w,
                       a[4] * x + a[5] * y + a[6] * z + a[7] * w,
                       a[8] * x + a[9] * y + a[10] * z + a[11] * w)
        if self.y_up:
            x, y, z = x, -z, y
        return [x, y, z]

    def point(self, p):
        return [c * CM for c in self._apply(p.x, p.y, p.z, 1.0)]

    def vector(self, v):
        return self._apply(v.x, v.y, v.z, 0.0)


def length_value(param):
    """A length parameter's value in mm, an angle's in degrees, anything else as is."""
    unit = (getattr(param, "unit", "") or "").strip()
    value = param.value
    if unit in ("deg", "rad") or "°" in unit:
        return math.degrees(value)
    if unit in ("mm", "cm", "m", "in", "ft", "um", "µm") or unit == "":
        return value * CM if unit != "" else value
    return value


def parameters(design):
    out = []
    try:
        users = design.userParameters
        user_names = set(users.item(i).name for i in range(users.count))
        everything = design.allParameters
        for i in range(everything.count):
            p = everything.item(i)
            try:
                out.append({"name": p.name, "expression": p.expression, "value": length_value(p),
                            "comment": getattr(p, "comment", "") or "", "isUser": p.name in user_names})
            except Exception:
                pass
    except Exception:
        pass
    return out


class SketchReader:
    def __init__(self, sketch, sid, frame, notes):
        self.sketch, self.sid, self.frame, self.notes = sketch, sid, frame, notes
        self.points, self.point_ids, self.curve_ids = [], {}, {}

    def pid(self, point):
        return self.point_ids.get(token(point))

    def cid(self, curve):
        return self.curve_ids.get(token(curve))

    def read(self):
        s = self.sketch
        # The sketch plane in the world: its transform (sketch → component) then the component's.
        t = s.transform
        origin, x_axis, y_axis, _ = t.getAsCoordinateSystem()
        plane = {"origin": self.frame.point(origin), "xAxis": self.frame.vector(x_axis), "yAxis": self.frame.vector(y_axis)}
        origin_token = token(s.originPoint) if getattr(s, "originPoint", None) is not None else None
        pts = s.sketchPoints
        for i in range(pts.count):
            p = pts.item(i)
            key = "p%d" % i
            self.point_ids[token(p)] = key
            g = p.geometry
            fixed = bool(getattr(p, "isFixed", False) or getattr(p, "isReference", False) or token(p) == origin_token)
            self.points.append({"id": key, "x": g.x * CM, "y": g.y * CM, "fixed": fixed})
        curves = []
        all_curves = s.sketchCurves
        for i in range(all_curves.count):
            c = all_curves.item(i)
            key = "c%d" % i
            try:
                entry = self.curve(c, key)
            except Exception:
                entry = None
            if entry is None:
                continue
            entry["construction"] = bool(getattr(c, "isConstruction", False))
            self.curve_ids[token(c)] = key
            curves.append(entry)
        return dict(plane, id=self.sid, name=s.name, points=self.points, curves=curves,
                    constraints=self.constraints(), dimensions=self.dimensions(), profiles=self.profiles())

    def curve(self, c, key):
        k = kind(c)
        if k == "SketchLine":
            return {"type": "line", "id": key, "start": self.pid(c.startSketchPoint), "end": self.pid(c.endSketchPoint)}
        if k == "SketchCircle":
            return {"type": "circle", "id": key, "center": self.pid(c.centerSketchPoint), "radius": c.radius * CM}
        if k == "SketchArc":
            start, end = c.startSketchPoint, c.endSketchPoint
            try:
                if c.geometry.normal.z < 0:          # clockwise in the sketch: the other way round
                    start, end = end, start
            except Exception:
                pass
            return {"type": "arc", "id": key, "center": self.pid(c.centerSketchPoint), "start": self.pid(start),
                    "end": self.pid(end), "radius": c.radius * CM}
        # Splines, ellipses, conics…: their shape as a fine polyline (exact profiles; not editable).
        ev = c.geometry.evaluator
        ok, p0, p1 = ev.getParameterExtents()
        ok, pts = ev.getStrokes(p0, p1, 0.001)
        if not ok or len(pts) < 2:
            return None
        closed = abs(pts[0].x - pts[-1].x) < 1e-7 and abs(pts[0].y - pts[-1].y) < 1e-7
        if closed:
            pts = pts[:-1]
        return {"type": "polyline", "id": key, "polyline": [[p.x * CM, p.y * CM] for p in pts], "closed": closed}

    def ref(self, entity):
        if entity is None:
            return None
        return self.pid(entity) if kind(entity) == "SketchPoint" else self.cid(entity)

    def constraints(self):
        out = []
        names = {"HorizontalConstraint": ("horizontal", ["line"]), "VerticalConstraint": ("vertical", ["line"]),
                 "CoincidentConstraint": ("coincident", ["point", "entity"]),
                 "ParallelConstraint": ("parallel", ["lineOne", "lineTwo"]),
                 "PerpendicularConstraint": ("perpendicular", ["lineOne", "lineTwo"]),
                 "TangentConstraint": ("tangent", ["curveOne", "curveTwo"]),
                 "EqualConstraint": ("equal", ["curveOne", "curveTwo"]),
                 "ConcentricConstraint": ("concentric", ["entityOne", "entityTwo"]),
                 "MidPointConstraint": ("midpoint", ["point", "midPointCurve"]),
                 "SymmetryConstraint": ("symmetry", ["entityOne", "entityTwo", "symmetryLine"])}
        cs = self.sketch.geometricConstraints
        for i in range(cs.count):
            c = cs.item(i)
            k = kind(c)
            if k not in names:
                continue
            name, fields = names[k]
            try:
                refs = [self.ref(getattr(c, f)) for f in fields]
            except Exception:
                continue
            if any(r is None for r in refs):
                continue
            out.append(dict(zip(["a", "b", "c"], refs), type=name))
        return out

    def dimensions(self):
        out = []
        ds = self.sketch.sketchDimensions
        for i in range(ds.count):
            d = ds.item(i)
            try:
                if not getattr(d, "isDriving", True):
                    continue
                k = kind(d)
                p = d.parameter
                value, expression = length_value(p), p.expression
                if k == "SketchLinearDimension":
                    orientation = str(getattr(d, "orientation", ""))
                    t = "distance"
                    try:
                        import adsk.fusion
                        if d.orientation == adsk.fusion.DimensionOrientations.HorizontalDimensionOrientation:
                            t = "horizontal"
                        elif d.orientation == adsk.fusion.DimensionOrientations.VerticalDimensionOrientation:
                            t = "vertical"
                    except Exception:
                        t = {"1": "horizontal", "2": "vertical"}.get(orientation, "distance")
                    a, b = self.ref(d.entityOne), self.ref(d.entityTwo)
                elif k == "SketchOffsetDimension":
                    t, a, b = "distance", self.ref(d.line), self.ref(d.entityTwo)
                elif k == "SketchDiameterDimension":
                    t, a, b = "diameter", self.ref(d.entity), None
                elif k == "SketchRadialDimension":
                    t, a, b = "radius", self.ref(d.entity), None
                elif k == "SketchAngularDimension":
                    t, a, b = "angle", self.ref(d.lineOne), self.ref(d.lineTwo)
                else:
                    continue
                if a is None:
                    continue
                entry = {"type": t, "a": a, "value": value, "expression": expression}
                if b is not None:
                    entry["b"] = b
                out.append(entry)
            except Exception:
                continue
        return out

    def profiles(self):
        out = []
        ps = self.sketch.profiles
        for i in range(ps.count):
            p = ps.item(i)
            try:
                area = p.areaProperties().area * CM * CM
                xs, ys = [], []
                for loop in p.profileLoops:
                    for pc in loop.profileCurves:
                        ev = pc.geometry.evaluator
                        ok, t0, t1 = ev.getParameterExtents()
                        ok, pts = ev.getStrokes(t0, t1, 0.001)
                        for q in pts:
                            # Profile curves may come in model space: back to the sketch's.
                            if abs(q.z) > 1e-7:
                                q = self.sketch.modelToSketchSpace(q)
                            xs.append(q.x * CM)
                            ys.append(q.y * CM)
                if xs:
                    out.append({"id": "P%d" % i, "area": area, "min": [min(xs), min(ys)], "max": [max(xs), max(ys)]})
            except Exception:
                continue
        return out


class HistoryReader:
    def __init__(self, design, y_up=False):
        self.design, self.y_up = design, y_up
        self.sketch_ids = {}
        self.sketches, self.features, self.notes = [], [], []
        # Components placed more than once: rebuilt at the first placement, the others copied.
        self.repeated = {}

    def frame_of(self, component):
        """World placement of a component: identity for the root, its first occurrence's
        transform; a component placed several times is noted with where its other (visible)
        placements are relative to the first, to be copied there."""
        root = self.design.rootComponent
        if component is None or token(component) == token(root):
            return Frame(None, self.y_up)
        occurrences = root.allOccurrencesByComponent(component)
        if occurrences.count < 1:
            return None
        first = occurrences.item(0)
        matrix = getattr(first, "transform2", None) or first.transform
        frame = Frame(matrix, self.y_up)
        key = token(component)
        if occurrences.count > 1 and key not in self.repeated:
            copies = []
            try:
                inverse = matrix.copy()
                inverse.invert()
                for i in range(1, occurrences.count):
                    occ = occurrences.item(i)
                    if not getattr(occ, "isLightBulbOn", True):
                        continue
                    m = (getattr(occ, "transform2", None) or occ.transform).copy()
                    m.transformBy(inverse)          # first⁻¹ · this: from the first placement to this one
                    copies.append(world_transform(frame, m))
                self.repeated[key] = {"id": key, "name": getattr(component, "name", "Componente"), "copies": copies}
            except Exception:
                self.notes.append("%s: posizioni delle copie non lette" % getattr(component, "name", "?"))
                self.repeated[key] = {"id": key, "name": getattr(component, "name", "Componente"), "copies": []}
        return frame

    def read(self):
        timeline = self.design.timeline
        for i in range(timeline.count):
            item = timeline.item(i)
            count, entity = len(self.features), None
            try:
                if getattr(item, "isSuppressed", False) or getattr(item, "isRolledBack", False):
                    continue
                entity = item.entity
                k = kind(entity)
                if k == "Sketch":
                    self.read_sketch(entity)
                elif k in ("FilletFeature", "ChamferFeature", "ShellFeature", "CombineFeature"):
                    # Their input edges and faces exist only before them: the timeline is rolled
                    # back to just before the feature to read them, then forward again.
                    rolled = False
                    try:
                        item.rollTo(True)
                        rolled = True
                    except Exception:
                        pass
                    try:
                        self.read_feature(entity, k)
                    finally:
                        if rolled:
                            try:
                                timeline.moveToEnd()
                            except Exception:
                                pass
                elif k in ("ExtrudeFeature", "RevolveFeature", "HoleFeature"):
                    self.read_feature(entity, k)
                elif k in ("RectangularPatternFeature", "CircularPatternFeature", "PathPatternFeature", "MirrorFeature"):
                    self.read_pattern(entity, k, item)
                elif k in ("ConstructionPlane", "ConstructionAxis", "ConstructionPoint", "Occurrence", "JointOrigin",
                           "Joint", "AsBuiltJoint", "RigidGroup"):
                    continue
                else:
                    self.features.append({"type": k, "name": getattr(entity, "name", k)})
            except Exception:
                self.notes.append("%s: %s" % (getattr(item, "name", "?"), traceback.format_exc().splitlines()[-1]))
            # The bodies each feature made or changed, by name: CAD Takeoff says which feature
            # kept a body from being rebuilt.
            try:
                made = entity.bodies if entity is not None else None
                names = [made.item(j).name for j in range(made.count)] if made is not None else []
                if names:
                    for entry in self.features[count:]:
                        entry.setdefault("bodies", names)
            except Exception:
                pass
            # Which component each feature belongs to (for the copies of repeated components).
            try:
                owner = entity.parentComponent if entity is not None else None
                if owner is not None and token(owner) != token(self.design.rootComponent):
                    for entry in self.features[count:]:
                        entry["component"] = token(owner)
            except Exception:
                pass
        return self.sketches, self.features

    def read_sketch(self, sketch):
        frame = self.frame_of(sketch.parentComponent)
        if frame is None:
            return
        sid = "S%d" % len(self.sketches)
        self.sketch_ids[token(sketch)] = (sid, frame)
        self.sketches.append(SketchReader(sketch, sid, frame, self.notes).read())

    def profile_key(self, profile):
        sketch = profile.parentSketch
        found = self.sketch_ids.get(token(sketch))
        if found is None:
            return None
        ps = sketch.profiles
        for i in range(ps.count):
            if token(ps.item(i)) == token(profile) or ps.item(i) == profile:
                return "%s/P%d" % (found[0], i)
        return None

    def profiles(self, entity):
        items = []
        try:
            if kind(entity) == "Profile":
                items = [entity]
            else:
                items = [entity.item(i) for i in range(entity.count)]
        except Exception:
            items = [entity]
        keys = []
        for p in items:
            if kind(p) != "Profile":
                return None                           # faces as profiles: not converted
            key = self.profile_key(p)
            if key is None:
                return None
            keys.append(key)
        return keys

    @staticmethod
    def operation(feature):
        try:
            import adsk.fusion
            ops = adsk.fusion.FeatureOperations
            return {ops.NewBodyFeatureOperation: "newBody", ops.JoinFeatureOperation: "join",
                    ops.CutFeatureOperation: "cut", ops.IntersectFeatureOperation: "intersect",
                    ops.NewComponentFeatureOperation: "newBody"}.get(feature.operation, "other")
        except Exception:
            return {0: "join", 1: "cut", 2: "intersect", 3: "newBody", 4: "newBody"}.get(feature.operation, "other")

    def read_feature(self, f, k):
        frame = self.frame_of(f.parentComponent)
        entry = {"type": k, "name": f.name}
        if frame is None:
            self.features.append(entry)
            return
        if k == "ExtrudeFeature":
            entry.update(type="extrude", operation=self.operation(f), profiles=self.profiles(f.profile))
            entry["extent"] = self.extent(f)
        elif k == "RevolveFeature":
            entry.update(type="revolve", operation=self.operation(f), profiles=self.profiles(f.profile))
            axis = f.axis
            if kind(axis) == "SketchLine" and self.sketch_ids.get(token(axis.parentSketch)):
                sid = self.sketch_ids[token(axis.parentSketch)][0]
                lines = axis.parentSketch.sketchCurves
                for i in range(lines.count):
                    if token(lines.item(i)) == token(axis):
                        entry["axis"] = {"curve": "c%d" % i, "sketch": sid}
            else:
                line = axis.geometry if kind(axis) != "BRepEdge" else axis.geometry.asInfiniteLine()
                entry["axis"] = {"origin": frame.point(line.origin), "direction": frame.vector(line.direction)}
            try:
                entry["angle"] = math.degrees(f.extentDefinition.angle.value)
            except Exception:
                entry["angle"] = 360.0
        elif k in ("FilletFeature", "ChamferFeature"):
            entry["type"] = "fillet" if k == "FilletFeature" else "chamfer"
            # The edges by size: sets of the same size are one step, every other size a step of
            # its own before it (CAD Takeoff rounds one size per step; the finished body is
            # checked against Fusion's, so corners that come out different are caught).
            groups = []                               # [size, expression, edges]
            sets = f.edgeSets
            for i in range(sets.count):
                es = sets.item(i)
                param = getattr(es, "radius", None) or getattr(es, "distance", None)
                if param is None:
                    self.features.append({"type": kind(es), "name": f.name})
                    return
                size = length_value(param)
                group = next((g for g in groups if abs(g[0] - size) <= 1e-9), None)
                if group is None:
                    group = [size, getattr(param, "expression", None), []]
                    groups.append(group)
                ents = es.edges
                for j in range(ents.count):
                    e = ents.item(j)
                    if kind(e) != "BRepEdge":
                        continue
                    ev = e.evaluator
                    ok, t0, t1 = ev.getParameterExtents()
                    samples = []
                    for t in (t0, (t0 + t1) / 2, t1):
                        ok, p = ev.getPointAtParameter(t)
                        samples.append(frame.point(p))
                    group[2].append(samples)
            if not groups:
                groups = [[None, None, []]]
            for n, (size, expression, edges) in enumerate(groups):
                step = entry if n == len(groups) - 1 else dict(entry)
                step.update(edges=edges, size=size)
                if expression:
                    step["sizeExpression"] = expression
                if len(groups) > 1:
                    step["name"] = "%s (%d)" % (f.name, n + 1)
                    if step is not entry:
                        self.features.append(step)
        elif k == "HoleFeature":
            self.read_hole(f, frame, entry)
        elif k == "CombineFeature":
            # Rolled back to just before it: the target and tools as they were, to be found among
            # the rebuilt bodies by volume and extent.
            target = bodies_info(f.targetBody, f.targetBody.name, frame, None)
            tools = []
            ents = f.toolBodies
            for i in range(ents.count):
                b = ents.item(i)
                info = bodies_info(b, b.name, frame, None)
                if info is None:
                    self.features.append({"type": "combina con corpi non misurabili", "name": f.name})
                    return
                tools.append(info)
            if target is None:
                self.features.append({"type": "combina con corpi non misurabili", "name": f.name})
                return
            entry.update(type="combine", operation=self.operation(f), targetBody=target, toolBodies=tools,
                         keepTools=bool(getattr(f, "isKeepToolBodies", False)))
        elif k == "ShellFeature":
            faces = []
            ents = f.inputEntities
            for i in range(ents.count):
                face = ents.item(i)
                if kind(face) != "BRepFace":
                    continue
                p = face.pointOnFace
                ok, normal = face.evaluator.getNormalAtPoint(p)
                faces.append([frame.point(p), frame.vector(normal)])
            entry.update(type="shell", faces=faces, size=length_value(f.insideThickness))
        self.features.append(entry)

    def read_hole(self, f, frame, entry):
        """A hole feature: its kind and sizes from Fusion's parameters, and each hole from its
        walls: the cylinders on one axis are one hole; it is drilled from its wide end (counterbore
        or countersink), else from the side away from its bottom, through all when it has none."""
        style = "simple"
        try:
            style = {0: "simple", 1: "counterbore", 2: "countersink"}.get(int(f.holeType), "simple")
        except Exception:
            pass
        sizes = {}
        for key, attr in (("diameter", "holeDiameter"), ("headDiameter", "counterboreDiameter"),
                          ("counterboreDepth", "counterboreDepth")):
            try:
                sizes[key] = length_value(getattr(f, attr))
            except Exception:
                pass
        if style == "countersink":
            try:
                sizes["headDiameter"] = length_value(f.countersinkDiameter)
                sizes["countersinkAngle"] = math.degrees(f.countersinkAngle.value)
            except Exception:
                pass
        try:
            sizes["diameterExpression"] = f.holeDiameter.expression
        except Exception:
            pass
        bottoms = []
        try:
            for face in f.endFaces:
                bottoms.append(face.pointOnFace)
        except Exception:
            pass
        groups = {}
        for face in f.sideFaces:
            g = face.geometry
            gk = kind(g)
            if gk not in ("Cylinder", "Cone"):
                continue
            axis = g.axis
            n = math.sqrt(axis.x ** 2 + axis.y ** 2 + axis.z ** 2)
            a = (axis.x / n, axis.y / n, axis.z / n)
            if a[0] < -1e-9 or (abs(a[0]) < 1e-9 and (a[1] < -1e-9 or (abs(a[1]) < 1e-9 and a[2] < 0))):
                a = (-a[0], -a[1], -a[2])            # one sign per axis direction
            o = g.origin
            t0 = o.x * a[0] + o.y * a[1] + o.z * a[2]
            foot = (o.x - a[0] * t0, o.y - a[1] * t0, o.z - a[2] * t0)   # the axis' point nearest the origin
            key = tuple(round(c, 5) for c in a + foot)
            ts = []
            for edge in face.edges:
                ev = edge.evaluator
                ok, e0, e1 = ev.getParameterExtents()
                for t in (e0, (e0 + e1) / 2, e1):
                    ok, q = ev.getPointAtParameter(t)
                    ts.append(q.x * a[0] + q.y * a[1] + q.z * a[2])
            if not ts:
                continue
            radius = getattr(g, "radius", 0.0)
            groups.setdefault(key, {"axis": a, "foot": foot, "parts": []})["parts"].append((min(ts), max(ts), radius, gk))
        holes = []
        for gr in groups.values():
            a, foot, parts = gr["axis"], gr["foot"], gr["parts"]
            bore = min((p for p in parts if p[3] == "Cylinder"), key=lambda p: p[2], default=None)
            if bore is None:
                continue
            lo, hi = min(p[0] for p in parts), max(p[1] for p in parts)
            wide = [p for p in parts if p is not bore]
            if wide:
                w = max(wide, key=lambda p: p[1] - p[0])
                entry_hi = (w[0] + w[1]) / 2 > (bore[0] + bore[1]) / 2
            elif bottoms:
                b = bottoms[0]
                tb = b.x * a[0] + b.y * a[1] + b.z * a[2]
                entry_hi = abs(tb - lo) < abs(tb - hi)
            else:
                entry_hi = True
            t_entry = hi if entry_hi else lo

            class P:
                pass
            c = P()
            c.x, c.y, c.z = (foot[0] + a[0] * t_entry, foot[1] + a[1] * t_entry, foot[2] + a[2] * t_entry)
            d = P()
            d.x, d.y, d.z = ((-1 if entry_hi else 1) * a[0], (-1 if entry_hi else 1) * a[1], (-1 if entry_hi else 1) * a[2])
            far = bore[0] if entry_hi else bore[1]
            holes.append({"center": frame.point(c), "direction": frame.vector(d),
                          "depth": abs(t_entry - far) * CM if bottoms else None,
                          "bore": 2 * bore[2] * CM})
        if not holes:
            return
        entry.update(type="hole", style=style, centers=[h["center"] for h in holes], direction=holes[0]["direction"],
                     directions=[h["direction"] for h in holes], depths=[h["depth"] for h in holes],
                     diameter=sizes.get("diameter", holes[0]["bore"]), depth=holes[0]["depth"])
        for key in ("headDiameter", "counterboreDepth", "countersinkAngle", "diameterExpression"):
            if key in sizes and (key != "counterboreDepth" or style == "counterbore") and (key != "headDiameter" or style != "simple"):
                entry[key] = sizes[key]

    def read_pattern(self, f, k, item=None):
        """A pattern or mirror of features (by name) or of bodies (measured as they were just
        before it, to be found among the rebuilt ones), and every copy's placement in the world
        (3×4, rotation and translation, mm)."""
        entry = {"type": "mirror" if k == "MirrorFeature" else "pattern", "name": f.name}
        frame = self.frame_of(f.parentComponent)
        inputs, bodies = [], []
        try:
            ents = f.inputEntities
            for i in range(ents.count):
                e = ents.item(i)
                if kind(e) == "BRepBody":
                    bodies.append(e)
                    continue
                if not kind(e).endswith("Feature"):
                    entry["inputKind"] = kind(e)
                    break
                inputs.append(e.name)
        except Exception:
            entry["inputKind"] = "unknown"
        entry["inputs"] = inputs
        if bodies and "inputKind" not in entry:
            if inputs:
                entry["inputKind"] = "corpi e feature insieme"
            elif frame is not None:
                entry["inputKind"] = "BRepBody"
                measured = []
                rolled = False
                try:
                    if item is not None:
                        item.rollTo(True)
                        rolled = True
                except Exception:
                    pass
                try:
                    # Read again after rolling back: the bodies as they were before the pattern.
                    try:
                        ents = f.inputEntities
                        bodies = [ents.item(i) for i in range(ents.count) if kind(ents.item(i)) == "BRepBody"]
                    except Exception:
                        pass
                    for b in bodies:
                        info = bodies_info(b, b.name, frame, None)
                        if info is None:
                            entry["inputKind"] = "corpi non misurabili"
                            break
                        measured.append(info)
                finally:
                    if rolled:
                        try:
                            self.design.timeline.moveToEnd()
                        except Exception:
                            pass
                entry["inputBodies"] = measured
        transforms = []
        try:
            if frame is None:
                raise ValueError("componente ripetuto")
            if k == "MirrorFeature":
                plane = f.mirrorPlane
                g = plane.geometry if kind(plane) != "BRepFace" else plane.geometry
                o, nrm = frame.point(g.origin), frame.vector(g.normal)
                ln = math.sqrt(sum(c * c for c in nrm))
                nrm = [c / ln for c in nrm]
                dot = sum(o[i] * nrm[i] for i in range(3))
                R = [[(1 if i == j else 0) - 2 * nrm[i] * nrm[j] for j in range(3)] for i in range(3)]
                transforms.append([R[i] + [2 * dot * nrm[i]] for i in range(3)])
            else:
                elements = f.patternElements
                for i in range(elements.count):
                    el = elements.item(i)
                    if getattr(el, "isSuppressed", False):
                        continue
                    T = world_transform(frame, el.transform)
                    identity = all(abs(T[r][c] - (1 if r == c else 0)) < 1e-9 for r in range(3) for c in range(3)) \
                        and all(abs(T[r][3]) < 1e-6 for r in range(3))
                    if not identity:
                        transforms.append(T)
        except Exception:
            entry["inputKind"] = entry.get("inputKind", "unreadable")
        entry["transforms"] = transforms
        self.features.append(entry)

    def extent(self, f):
        """How far the extrusion goes, parametric where Fusion says it (distance, symmetric,
        two sides, offset start), and in any case where it really starts and ends along the
        sketch's normal (measured on its start and end faces), so every extent comes in right."""
        try:
            info = self.extent_one(f)
            if getattr(f, "hasTwoExtents", False):
                info = {"type": "twoSides"}
                try:
                    d1, d2 = f.extentOne.distance, f.extentTwo.distance
                    info.update(distance=length_value(d1), expression=d1.expression,
                                distance2=length_value(d2), expression2=d2.expression)
                except Exception:
                    pass
            start = getattr(f, "startExtent", None)
            sk = kind(start) if start is not None else "NoneType"
            if sk == "OffsetStartDefinition":
                try:
                    off = start.offset
                    info.update(start=length_value(off), startExpression=getattr(off, "expression", None))
                except Exception:
                    info["startType"] = sk
            elif sk not in ("ProfilePlaneStartDefinition", "NoneType"):
                info["startType"] = sk
            measured = self.measure(f)
            if measured is not None:
                info.update(measuredStart=measured[0], measuredEnd=measured[1])
            return info
        except Exception:
            return {"type": "unknown"}

    def measure(self, f):
        """Where the extrusion starts and ends (mm along its sketch's normal, from the sketch)."""
        try:
            prof = f.profile
            p = prof if kind(prof) == "Profile" else prof.item(0)
            o, x, y, z = p.parentSketch.transform.getAsCoordinateSystem()
            n = math.sqrt(z.x ** 2 + z.y ** 2 + z.z ** 2)

            def along(faces):
                ts = []
                for i in range(faces.count):
                    q = faces.item(i).pointOnFace
                    ts.append(((q.x - o.x) * z.x + (q.y - o.y) * z.y + (q.z - o.z) * z.z) / n * CM)
                return sum(ts) / len(ts) if ts else None
            s, e = along(f.startFaces), along(f.endFaces)
            if s is None or e is None:
                return None
            return (s, e)
        except Exception:
            return None

    def extent_one(self, f):
        e = f.extentOne
        taper = 0.0
        try:
            taper = math.degrees(f.taperAngleOne.value)
        except Exception:
            pass
        ek = kind(e)
        if ek == "DistanceExtentDefinition":
            d = e.distance
            return {"type": "distance", "distance": length_value(d), "expression": d.expression, "taper": taper}
        if ek == "SymmetricExtentDefinition":
            d = e.distance
            full = getattr(e, "isFullLength", True)
            value = length_value(d) * (1 if full else 2)
            expression = d.expression if full else "2 * (%s)" % d.expression
            return {"type": "symmetric", "distance": value, "expression": expression, "taper": taper}
        if ek == "ThroughAllExtentDefinition":
            reversed_ = False
            try:
                import adsk.fusion
                reversed_ = e.direction == adsk.fusion.ExtentDirections.NegativeExtentDirection
            except Exception:
                pass
            return {"type": "through", "reversed": reversed_}
        return {"type": ek, "taper": taper}


class _P:
    def __init__(self, x, y, z):
        self.x, self.y, self.z = x, y, z


def world_transform(frame, m):
    """A transform of component space as it acts on the world (3×4: rotation | translation, mm):
    the frame's inverse, the transform, the frame again."""
    o, x, y, z = m.getAsCoordinateSystem()
    A = [frame.vector(_P(1, 0, 0)), frame.vector(_P(0, 1, 0)), frame.vector(_P(0, 0, 1))]
    B = [frame.vector(x), frame.vector(y), frame.vector(z)]
    R = [[sum(B[k][i] * A[k][j] for k in range(3)) for j in range(3)] for i in range(3)]
    tf, ot = frame.point(_P(0, 0, 0)), frame.point(o)
    t = [ot[i] - sum(R[i][j] * tf[j] for j in range(3)) for i in range(3)]
    return [R[i] + [t[i]] for i in range(3)]


def bodies_info(body, name, frame, mesh_index):
    """The finished body, to check the rebuilt one: volume (mm³) and extent (world, mm)."""
    try:
        volume = body.physicalProperties.volume * CM ** 3
        box = body.boundingBox
        corners = [frame.point(p) for p in _corners(box.minPoint, box.maxPoint)]
        lo = [min(c[i] for c in corners) for i in range(3)]
        hi = [max(c[i] for c in corners) for i in range(3)]
        return {"name": name, "volume": volume, "min": lo, "max": hi, "mesh": mesh_index}
    except Exception:
        return None


def _corners(a, b):
    class P:
        pass
    out = []
    for x in (a.x, b.x):
        for y in (a.y, b.y):
            for z in (a.z, b.z):
                p = P()
                p.x, p.y, p.z = x, y, z
                out.append(p)
    return out


def history(design, y_up, body_entries):
    """The `fusion` block: `body_entries` = [(body, name, mesh index)] in the .ftk's order
    (world-placed bodies, so their frame is only the Y-up turn)."""
    try:
        if getattr(design, "designType", 1) == 0:     # direct modelling: no history to rebuild
            return None
    except Exception:
        pass
    reader = HistoryReader(design, y_up)
    sketches, features = reader.read()
    world = Frame(None, y_up)
    bodies = [b for b in (bodies_info(body, name, world, i) for body, name, i in body_entries) if b]
    return {"version": 1, "parameters": parameters(design), "sketches": sketches, "features": features,
            "bodies": bodies, "notes": reader.notes, "components": list(reader.repeated.values())}
