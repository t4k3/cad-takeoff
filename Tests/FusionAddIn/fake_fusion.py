"""Runs the Fusion 360 add-in's export against a stand-in for the Fusion API (`adsk`).

Fusion itself cannot run in CI: this checks the add-in's own logic (units, Y-up rotation,
components, colours, the .ftk JSON) with a cube body in the root and one in a component.
The produced file is then opened by the real CADCore (Check.swift).
"""
import importlib.util
import os
import sys
import types

out = sys.argv[1]

# --- minimal adsk stand-in -------------------------------------------------------------
adsk = types.ModuleType("adsk")
core = types.ModuleType("adsk.core")
fusion = types.ModuleType("adsk.fusion")
adsk.core, adsk.fusion = core, fusion


class Handler:  # base classes the add-in subclasses
    pass


for name in ("CommandEventHandler", "InputChangedEventHandler", "CommandCreatedEventHandler", "DocumentEventHandler"):
    setattr(core, name, Handler)
core.DefaultModelingOrientations = types.SimpleNamespace(YUpModelingOrientation=1, ZUpModelingOrientation=2)
fusion.TriangleMeshQualityOptions = types.SimpleNamespace(HighQualityTriangleMesh=3)


class Colour:
    def __init__(self, r, g, b):
        self.red, self.green, self.blue = r, g, b


class ColourProperty:
    def __init__(self, c):
        self.value = c


class Props:
    def __init__(self, c):
        self.c = c
        self.count = 1

    def itemByName(self, name):
        return ColourProperty(self.c) if name == "Color" else None

    def item(self, i):
        return ColourProperty(self.c)


core.ColorProperty = types.SimpleNamespace(cast=lambda p: p)


def cube(x0, y0, z0, s):
    """Closed cube in centimetres (Fusion's internal unit), outward CCW triangles."""
    v = [(x0 + dx * s, y0 + dy * s, z0 + dz * s) for dz in (0, 1) for dy in (0, 1) for dx in (0, 1)]
    quads = [(0, 2, 3, 1), (4, 5, 7, 6), (0, 1, 5, 4), (2, 6, 7, 3), (0, 4, 6, 2), (1, 3, 7, 5)]
    tris = [i for a, b, c, d in quads for i in (a, b, c, a, c, d)]
    return [c for p in v for c in p], tris


def drilled_cube():
    """The 2 cm Base cube as Fusion would mesh it once drilled (centimetres): two counterbored
    holes from the Z = 2 face (X 0.6 and 1.5, Y 1; head Ø0.8 × 0.2, bore Ø0.45 through), 64 sides
    each. CAD Takeoff checks the body it rebuilds against this mesh facet by facet, so it must
    be the real shape (geometrically closed, outward triangles)."""
    import math
    coords, tris = [], []

    def tri(a, b, c):
        for p in (a, b, c):
            tris.append(len(coords) // 3)
            coords.extend(p)

    def quad(a, b, c, d):
        tri(a, b, c)
        tri(a, c, d)

    # The four walls without holes.
    quad((0, 0, 0), (2, 0, 0), (2, 0, 2), (0, 0, 2))      # Y = 0
    quad((2, 2, 0), (0, 2, 0), (0, 2, 2), (2, 2, 2))      # Y = 2
    quad((0, 2, 0), (0, 0, 0), (0, 0, 2), (0, 2, 2))      # X = 0
    quad((2, 0, 0), (2, 2, 0), (2, 2, 2), (2, 0, 2))      # X = 2
    # Each hole in its half of the cube (split at X = 1.05): top and bottom faces as rings from
    # the hole's rim to the half's rectangle, then the head wall, the step and the bore wall.
    for cx, x0, x1 in ((0.6, 0.0, 1.05), (1.5, 1.05, 2.0)):
        cy = 1.0
        corners = [math.atan2(y - cy, x - cx) % (2 * math.pi) for x in (x0, x1) for y in (0.0, 2.0)]
        angles = sorted(set([2 * math.pi * k / 64 for k in range(64)] + corners))

        def rim(r, z):
            return [(cx + r * math.cos(a), cy + r * math.sin(a), z) for a in angles]

        def edge(z):
            out = []
            for a in angles:
                dx, dy = math.cos(a), math.sin(a)
                t = min(((x1 if dx > 0 else x0) - cx) / dx if abs(dx) > 1e-12 else 1e9,
                        ((2.0 if dy > 0 else 0.0) - cy) / dy if abs(dy) > 1e-12 else 1e9)
                out.append((cx + t * dx, cy + t * dy, z))
            return out
        n = len(angles)
        head_top, head_low, bore_top, bore_low = rim(0.4, 2.0), rim(0.4, 1.8), rim(0.225, 1.8), rim(0.225, 0.0)
        top, bottom = edge(2.0), edge(0.0)
        for i in range(n):
            j = (i + 1) % n
            quad(head_top[i], top[i], top[j], head_top[j])                  # Z = 2, facing up
            quad(bore_low[j], bottom[j], bottom[i], bore_low[i])            # Z = 0, facing down
            quad(head_top[i], head_top[j], head_low[j], head_low[i])        # head wall, facing the axis
            quad(bore_top[i], head_low[i], head_low[j], bore_top[j])        # the step, facing up
            quad(bore_top[i], bore_top[j], bore_low[j], bore_low[i])        # bore wall, facing the axis
    return coords, tris


class Body:
    def __init__(self, name, mesh, colour, visible=True):
        self.name, self.isVisible, self.isSolid = name, visible, True
        coords, idx = mesh
        calc = types.SimpleNamespace(setQuality=lambda q: None,
                                     calculate=lambda: types.SimpleNamespace(nodeCoordinatesAsDouble=coords, nodeIndices=idx))
        self.meshManager = types.SimpleNamespace(createMeshCalculator=lambda: calc)
        self.appearance = types.SimpleNamespace(appearanceProperties=Props(colour))


# --- the Base cube's history: a 2 × 2 cm square sketched on XY, sides «lato», extruded 2 cm ---
class Obj(types.SimpleNamespace):
    """A Fusion object: its type name and a stable token."""
    def __init__(self, kind, **kw):
        super().__init__(objectType="adsk::fusion::" + kind, entityToken="%s-%d" % (kind, id(self)), **kw)


class Coll(list):
    @property
    def count(self):
        return len(self)

    def item(self, i):
        return self[i]


def P3(x, y, z=0.0):
    return types.SimpleNamespace(x=x, y=y, z=z)


class Evaluator:
    def __init__(self, pts):
        self.pts = pts

    def getParameterExtents(self):
        return True, 0.0, 1.0

    def getStrokes(self, t0, t1, tol):
        return True, self.pts

    def getPointAtParameter(self, t):
        a, b = self.pts[0], self.pts[-1]
        return True, P3(a.x + (b.x - a.x) * t, a.y + (b.y - a.y) * t, a.z + (b.z - a.z) * t)


class Matrix:
    def getAsCoordinateSystem(self):
        return P3(0, 0, 0), P3(1, 0, 0), P3(0, 1, 0), P3(0, 0, 1)


class Param:
    def __init__(self, name, expression, value, unit="mm", comment=""):
        self.name, self.expression, self.value, self.unit, self.comment = name, expression, value, unit, comment


corners = [Obj("SketchPoint", geometry=P3(x, y), isFixed=(x == 0 and y == 0)) for x, y in ((0, 0), (2, 0), (2, 2), (0, 2))]
lines = [Obj("SketchLine", startSketchPoint=corners[i], endSketchPoint=corners[(i + 1) % 4], isConstruction=False) for i in range(4)]
lato = Param("lato", "20 mm", 2.0)
profile_curves = [types.SimpleNamespace(geometry=types.SimpleNamespace(evaluator=Evaluator([P3(0, 0), P3(2, 0), P3(2, 2), P3(0, 2)])))]
profile = Obj("Profile", areaProperties=lambda: types.SimpleNamespace(area=4.0),
              profileLoops=[types.SimpleNamespace(profileCurves=profile_curves)])
sketch = Obj("Sketch", name="Schizzo1", transform=Matrix(), originPoint=corners[0], sketchPoints=Coll(corners),
             sketchCurves=Coll(lines), profiles=Coll([profile]),
             geometricConstraints=Coll([Obj("HorizontalConstraint", line=lines[0]), Obj("HorizontalConstraint", line=lines[2]),
                                        Obj("VerticalConstraint", line=lines[1]), Obj("VerticalConstraint", line=lines[3])]),
             sketchDimensions=Coll([Obj("SketchLinearDimension", isDriving=True, orientation=1, parameter=Param("d1", "lato", 2.0),
                                        entityOne=corners[0], entityTwo=corners[1]),
                                    Obj("SketchLinearDimension", isDriving=True, orientation=2, parameter=Param("d2", "lato", 2.0),
                                        entityOne=corners[1], entityTwo=corners[2])]))
profile.parentSketch = sketch
extrude = Obj("ExtrudeFeature", name="Estrusione1", profile=profile, operation=3, hasTwoExtents=False,
              extentOne=Obj("DistanceExtentDefinition", distance=Param("d3", "lato", 2.0)),
              taperAngleOne=Param("d4", "0 deg", 0.0, "deg"),
              startFaces=Coll([Obj("BRepFace", pointOnFace=P3(1, 1, 0))]), endFaces=Coll([Obj("BRepFace", pointOnFace=P3(1, 1, 2))]))
# A counterbored hole (Ø4.5, head Ø8 × 2 deep) through the cube's top at (0.6, 1), then a pattern of it.
def rim(x, y, z, r):
    return Obj("BRepEdge", evaluator=Evaluator([P3(x + r, y, z), P3(x - r, y, z)]))
def wall(r, z0, z1):
    return Obj("BRepFace", geometry=Obj("Cylinder", origin=P3(0.6, 1, 0), axis=P3(0, 0, 1), radius=r),
               edges=[rim(0.6, 1, z0, r), rim(0.6, 1, z1, r)])
hole = Obj("HoleFeature", name="Foro1", holeType=1, holeDiameter=Param("d5", "4.5 mm", 0.45), counterboreDiameter=Param("d6", "8 mm", 0.8),
           counterboreDepth=Param("d7", "2 mm", 0.2), sideFaces=[wall(0.225, 0.0, 2.0), wall(0.4, 1.8, 2.0)], endFaces=Coll([]))
class Shift:
    def __init__(self, dx):
        self.dx = dx
    def getAsCoordinateSystem(self):
        return P3(self.dx, 0, 0), P3(1, 0, 0), P3(0, 1, 0), P3(0, 0, 1)
pattern = Obj("RectangularPatternFeature", name="Serie1", inputEntities=Coll([hole]),
              patternElements=Coll([types.SimpleNamespace(transform=Shift(0.0), isSuppressed=False),
                                    types.SimpleNamespace(transform=Shift(0.9), isSuppressed=False)]))
timeline = Coll([types.SimpleNamespace(entity=sketch, isSuppressed=False, isRolledBack=False),
                 types.SimpleNamespace(entity=extrude, isSuppressed=False, isRolledBack=False),
                 types.SimpleNamespace(entity=hole, isSuppressed=False, isRolledBack=False),
                 types.SimpleNamespace(entity=pattern, isSuppressed=False, isRolledBack=False)])

base = Body("Base", drilled_cube(), Colour(200, 30, 30))
# The cube with its two counterbored holes (bore Ø4.5 × 18, head Ø8 × 2), in cm³.
import math
base.physicalProperties = types.SimpleNamespace(volume=8.0 - 2 * math.pi * (0.225 ** 2 * 1.8 + 0.4 ** 2 * 0.2))
base.boundingBox = types.SimpleNamespace(minPoint=P3(0, 0, 0), maxPoint=P3(2, 2, 2))
# «Combina»: a 1 cm cube cut from the base, the tool kept (read rolled back: bodies as they were).
tool = Body("Utensile", cube(0, 0, 0, 1), Colour(0, 0, 0))
tool.physicalProperties = types.SimpleNamespace(volume=1.0)
tool.boundingBox = types.SimpleNamespace(minPoint=P3(0, 0, 0), maxPoint=P3(1, 1, 1))
combine = Obj("CombineFeature", name="Combina1", targetBody=base, toolBodies=Coll([tool]), operation=1, isKeepToolBodies=True)
timeline.append(types.SimpleNamespace(entity=combine, isSuppressed=False, isRolledBack=False))
# A pattern of a body (the tool, 1 cm, measured as it was before), one copy 3 cm along X.
body_pattern = Obj("RectangularPatternFeature", name="Serie2", inputEntities=Coll([Obj("BRepBody", name="Utensile",
                   physicalProperties=tool.physicalProperties, boundingBox=tool.boundingBox)]),
                   patternElements=Coll([types.SimpleNamespace(transform=Shift(0.0), isSuppressed=False),
                                         types.SimpleNamespace(transform=Shift(3.0), isSuppressed=False)]))
timeline.append(types.SimpleNamespace(entity=body_pattern, isSuppressed=False, isRolledBack=False))
root = types.SimpleNamespace(
    bRepBodies=[base, Body("Nascosto", cube(9, 9, 9, 1), Colour(0, 0, 0), visible=False)],
    allOccurrences=[types.SimpleNamespace(name="Perno:1", isLightBulbOn=True,
                                          bRepBodies=[Body("Corpo1", cube(5, 0, 0, 1), Colour(20, 40, 220))])])
design = types.SimpleNamespace(rootComponent=root, designType=1, timeline=timeline,
                               userParameters=Coll([lato]), allParameters=Coll([lato, Param("d1", "lato", 2.0),
                                                                               Param("d2", "lato", 2.0), Param("d3", "lato", 2.0)]))
sketch.parentComponent = root
extrude.parentComponent = root
hole.parentComponent = root
pattern.parentComponent = root
combine.parentComponent = root
body_pattern.parentComponent = root
fusion.Design = types.SimpleNamespace(cast=lambda p: p)
app = types.SimpleNamespace(
    activeProduct=design, activeDocument=types.SimpleNamespace(name="Staffa v3"),
    preferences=types.SimpleNamespace(generalPreferences=types.SimpleNamespace(defaultModelingOrientation=1)))  # Y up
sys.modules["adsk"], sys.modules["adsk.core"], sys.modules["adsk.fusion"] = adsk, core, fusion

# --- run the add-in's export -------------------------------------------------------------
here = os.path.dirname(os.path.abspath(__file__))
spec = importlib.util.spec_from_file_location("addin", os.path.join(here, "../../App/Resources/FusionAddIn/FusionTakeoffExport.py"))
addin = importlib.util.module_from_spec(spec)
spec.loader.exec_module(addin)
path, count = addin.export_design(app, out)
assert count == 2 and os.path.basename(path) == "Staffa v3.ftk", (path, count)
# The extrusion's real start and end along its sketch's normal (mm), measured on its faces.
import json
with open(path) as fh:
    extent = json.load(fh)["fusion"]["features"][0]["extent"]
assert abs(extent["measuredStart"]) < 1e-9 and abs(extent["measuredEnd"] - 20) < 1e-9, extent
# The hole: counterbored, one hole drilled from the top (Fusion Y-up: its Z is our −Y), through.
with open(path) as fh:
    feats = json.load(fh)["fusion"]["features"]
h = feats[1]
assert h["type"] == "hole" and h["style"] == "counterbore" and abs(h["diameter"] - 4.5) < 1e-9 and abs(h["headDiameter"] - 8) < 1e-9, h
assert abs(h["counterboreDepth"] - 2) < 1e-9 and len(h["centers"]) == 1 and h["depth"] is None, h
assert [round(c, 6) for c in h["centers"][0]] == [6.0, -20.0, 10.0] and [round(c, 6) for c in h["direction"]] == [0, 1, 0], h
# The pattern: the hole once more, 9 mm along X (the identity element left out).
sp = feats[2]
assert sp["type"] == "pattern" and sp["inputs"] == ["Foro1"] and len(sp["transforms"]) == 1, sp
assert [round(v, 6) for v in sp["transforms"][0][0]] == [1, 0, 0, 9], sp
# The combine: operation, kept tools, and both bodies measured in mm (Y-up turned Z-up).
cb = feats[3]
assert cb["type"] == "combine" and cb["operation"] == "cut" and cb["keepTools"] is True, cb
assert abs(cb["toolBodies"][0]["volume"] - 1000) < 1e-6 and cb["targetBody"]["name"] == "Base", cb
assert [round(v, 6) for v in cb["toolBodies"][0]["max"]] == [10, 0, 10], cb
# The body pattern: the body measured, one copy 30 mm along X.
bp = feats[4]
assert bp["type"] == "pattern" and bp["inputKind"] == "BRepBody" and bp["inputs"] == [], bp
assert abs(bp["inputBodies"][0]["volume"] - 1000) < 1e-6 and [round(v, 6) for v in bp["transforms"][0][0]] == [1, 0, 0, 30], bp
print("fake Fusion export:", path)

# --- a component placed three times: rebuilt at the first placement, the others as copies ----
class M4:
    """adsk.core.Matrix3D as the history reader uses it (row-major 4×4, cm)."""
    def __init__(self, rows):
        self.r = [list(r) for r in rows]
    def asArray(self):
        return [c for row in self.r for c in row]
    def copy(self):
        return M4(self.r)
    def invert(self):
        R = [row[:3] for row in self.r[:3]]
        t = [self.r[i][3] for i in range(3)]
        Rt = [[R[j][i] for j in range(3)] for i in range(3)]
        ti = [-sum(Rt[i][j] * t[j] for j in range(3)) for i in range(3)]
        self.r = [Rt[i] + [ti[i]] for i in range(3)] + [[0, 0, 0, 1]]
        return True
    def transformBy(self, other):   # self = other · self
        self.r = [[sum(other.r[i][k] * self.r[k][j] for k in range(4)) for j in range(4)] for i in range(4)]
        return True
    def getAsCoordinateSystem(self):
        a = self.r
        return P3(a[0][3], a[1][3], a[2][3]), P3(a[0][0], a[1][0], a[2][0]), P3(a[0][1], a[1][1], a[2][1]), P3(a[0][2], a[1][2], a[2][2])

def placed(dx, quarter=False):
    rot = [[0, -1, 0], [1, 0, 0], [0, 0, 1]] if quarter else [[1, 0, 0], [0, 1, 0], [0, 0, 1]]
    return M4([rot[0] + [dx], rot[1] + [0], rot[2] + [0], [0, 0, 0, 1]])

history = addin.load_history()
spacer = types.SimpleNamespace(name="Distanziale", entityToken="comp-spacer")
occurrences = Coll([types.SimpleNamespace(transform2=placed(1.0), isLightBulbOn=True),
                    types.SimpleNamespace(transform2=placed(4.0), isLightBulbOn=True),
                    types.SimpleNamespace(transform2=placed(7.0, quarter=True), isLightBulbOn=True),
                    types.SimpleNamespace(transform2=placed(9.0), isLightBulbOn=False)])
root.allOccurrencesByComponent = lambda c: occurrences if c is spacer else Coll([])
reader = history.HistoryReader(design, False)
frame = reader.frame_of(spacer)
assert [round(v, 6) for v in frame.point(P3(0, 0, 0))] == [10, 0, 0], "first placement"
copies = reader.repeated["comp-spacer"]["copies"]
assert len(copies) == 2, copies          # the hidden fourth placement left out
# From the first placement (x 10 mm) to the second (x 40): 30 mm along X; to the third: turned a
# quarter about Z at x 70, i.e. p → R·(p − 10) + 70.
assert [[round(v, 6) for v in row] for row in copies[0]] == [[1, 0, 0, 30], [0, 1, 0, 0], [0, 0, 1, 0]], copies[0]
assert [[round(v, 6) for v in row] for row in copies[1]] == [[0, -1, 0, 70], [1, 0, 0, -10], [0, 0, 1, 0]], copies[1]
print("fake Fusion repeated component: copies relative to the first placement")

# --- a design changed and saved in CAD Takeoff is never written over ---------------------------
edited = os.path.join(out, "modificati")
os.makedirs(edited, exist_ok=True)
first, _ = addin.export_design(app, edited)
assert os.path.basename(first) == "Staffa v3.ftk" and addin.last_kept is None, first
again, _ = addin.export_design(app, edited)             # the add-in's own export: replaced as always
assert again == first and addin.last_kept is None, again
with open(first, "w", encoding="utf-8") as fh:          # CAD Takeoff saves its JSON on several lines
    fh.write('{\n  "version" : 2\n}')
aside, _ = addin.export_design(app, edited)
assert os.path.basename(aside) == "Staffa v3 (da Fusion).ftk" and addin.last_kept == first, aside
with open(first, encoding="utf-8") as fh:
    assert fh.read() == '{\n  "version" : 2\n}', "the changed design is as it was"
later, _ = addin.export_design(app, edited)             # the export aside is the add-in's: replaced
assert later == aside, later
print("fake Fusion: a design changed in CAD Takeoff is left alone, the export goes next to it")


# --- a fillet with two radii: one step per radius, its expression kept ---------------------------
def brep_edge(a, b):
    return Obj("BRepEdge", evaluator=Evaluator([a, b]))


fillet = Obj("FilletFeature", name="Raccordo1", parentComponent=root, edgeSets=Coll([
    types.SimpleNamespace(radius=Param("d9", "raggio", 0.3), edges=Coll([brep_edge(P3(0, 0, 0), P3(0, 0, 2))])),
    types.SimpleNamespace(radius=Param("d10", "1 mm", 0.1), edges=Coll([brep_edge(P3(2, 0, 0), P3(2, 0, 2))])),
    types.SimpleNamespace(radius=Param("d11", "raggio", 0.3), edges=Coll([brep_edge(P3(2, 2, 0), P3(2, 2, 2))]))]))
reader = history.HistoryReader(design, False)
reader.read_feature(fillet, "FilletFeature")
steps = reader.features
assert [s["name"] for s in steps] == ["Raccordo1 (1)", "Raccordo1 (2)"] and all(s["type"] == "fillet" for s in steps), steps
assert [round(s["size"], 9) for s in steps] == [3.0, 1.0] and [len(s["edges"]) for s in steps] == [2, 1], steps
assert [s.get("sizeExpression") for s in steps] == ["raggio", "1 mm"], steps
assert [round(c, 6) for c in steps[1]["edges"][0][1]] == [20, 0, 10], steps[1]
one = history.HistoryReader(design, False)
one.read_feature(Obj("ChamferFeature", name="Smusso1", parentComponent=root, edgeSets=Coll([
    types.SimpleNamespace(distance=Param("d12", "2 mm", 0.2), edges=Coll([brep_edge(P3(0, 0, 0), P3(2, 0, 0))]))])), "ChamferFeature")
assert [(s["name"], s["type"], round(s["size"], 9)) for s in one.features] == [("Smusso1", "chamfer", 2.0)], one.features
print("fake Fusion: fillets and chamfers by size, one step each")
