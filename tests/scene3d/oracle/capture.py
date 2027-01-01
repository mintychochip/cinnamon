import bmesh
import bpy
import hashlib
import json
import platform
from mathutils import Vector
import sys
from pathlib import Path


def vector(values):
    return [float(v) for v in values]


def create(op, p):
    mesh = bpy.ops.mesh
    if op == "mesh":
        data = bpy.data.meshes.new(p["id"])
        data.from_pydata(p["vertices"], p.get("edges", []), p["faces"])
        for attr in p.get("attributes", []):
            field = data.attributes.new(attr["name"], "FLOAT", attr["domain"].upper())
            for record, value in zip(field.data, attr["values"], strict=True):
                record.value = value
        if "uvs" in p:
            layer = data.uv_layers.new()
            for loop, uv in zip(layer.data, p["uvs"], strict=True):
                loop.uv = uv
        obj = bpy.data.objects.new(p["id"], data)
        bpy.context.collection.objects.link(obj)
        return obj
    if op == "cube":
        mesh.primitive_cube_add(size=float(p.get("size", 2)))
    elif op == "plane":
        mesh.primitive_plane_add(size=p["size"])
    elif op == "grid":
        mesh.primitive_grid_add(size=p["size"], x_subdivisions=p["x_segments"],
                                y_subdivisions=p["y_segments"])
    elif op == "sphere":
        mesh.primitive_uv_sphere_add(radius=p["radius"], segments=p["segments"], ring_count=p["rings"])
    elif op == "cylinder":
        mesh.primitive_cylinder_add(radius=p["radius"], vertices=p["segments"], depth=p["depth"])
    elif op == "cone":
        mesh.primitive_cone_add(radius1=p["radius"], radius2=p.get("radius2", 0),
                                vertices=p["segments"], depth=p["depth"])
    elif op == "torus":
        mesh.primitive_torus_add(major_radius=p["radius"], minor_radius=p["minor_radius"],
                                 major_segments=p["segments"], minor_segments=p["rings"])
    return bpy.context.object


def transform(obj, p):
    for field, path in [("location", "location"), ("scale", "scale"),
                        ("rotation", "rotation_euler"), ("quaternion", "rotation_quaternion")]:
        if field not in p:
            continue
        if field == "rotation":
            obj.rotation_mode = "XYZ"
        elif field == "quaternion":
            obj.rotation_mode = "QUATERNION"
        setattr(obj, path, p[field])
        if p["op"] == "keyframe":
            obj.keyframe_insert(data_path=path, frame=p["frame"])


def modifier(objects, op, p):
    mod = objects[p["id"]].modifiers.new(op, "SUBSURF" if op == "subdivision" else op.upper())
    if op == "array":
        mod.use_relative_offset = False
        mod.use_constant_offset = True
        mod.constant_offset_displace = p["offset"]
        mod.count = p["count"]
    elif op == "mirror":
        mod.use_axis = tuple(axis == p["axis"] for axis in "xyz")
        mod.use_clip = mod.use_mirror_merge = False
    elif op == "solidify":
        mod.thickness = p["thickness"]
        mod.offset = -1
    elif op == "subdivision":
        mod.subdivision_type = "CATMULL_CLARK"
        mod.levels = p["levels"]
        mod.use_limit_surface = False
    elif op == "boolean":
        mod.object = objects[p["other"]]
        mod.operation = p["mode"].upper()


def edit(data, op, p):
    bm = bmesh.new()
    bm.from_mesh(data)
    bm.faces.ensure_lookup_table()
    bm.verts.ensure_lookup_table()
    if op == "extrude":
        face = bm.faces[p["face"]]
        delta = face.normal * p["distance"]
        standalone = all(len(edge.link_faces) == 1 for edge in face.edges)
        region = bmesh.ops.extrude_face_region(bm, geom=[face])
        verts = [v for v in region["geom"] if isinstance(v, bmesh.types.BMVert)]
        bmesh.ops.translate(bm, verts=verts, vec=delta)
        if not standalone:
            bmesh.ops.delete(bm, geom=[face], context="FACES_ONLY")
    elif op == "inset":
        bmesh.ops.inset_individual(bm, faces=[bm.faces[p["face"]]], thickness=p["distance"],
                                   use_even_offset=p.get("even", True))
    elif op == "bevel":
        bmesh.ops.bevel(bm, geom=list(bm.edges), offset=p["distance"], segments=1, affect="EDGES")
    elif op == "subdivide":
        bmesh.ops.subdivide_edges(bm, edges=list(bm.edges), cuts=1, use_grid_fill=True)
    elif op == "delete":
        bmesh.ops.delete(bm, geom=[bm.faces[i] for i in p["faces"]], context="FACES")
    elif op == "merge":
        verts = [bm.verts[i] for i in p["vertices"]]
        center = sum((v.co for v in verts), Vector()) / len(verts)
        bmesh.ops.pointmerge(bm, verts=verts, merge_co=center)
    bm.to_mesh(data)
    bm.free()
    data.update()


def main():
    args = sys.argv[sys.argv.index("--") + 1:]
    if len(args) != 2:
        raise ValueError("usage: capture.py -- CASE OUTDIR")
    case_path, outdir = map(Path, args)
    case_bytes = case_path.read_bytes()
    case = json.loads(case_bytes)
    if case.get("version") != 1:
        raise ValueError("unsupported case version")
    bpy.ops.wm.read_factory_settings(use_empty=True)
    objects = {}
    for operation in case["operations"]:
        op = operation["op"]
        ident = operation["id"]
        if op in ("cube", "plane", "grid", "sphere", "cylinder", "cone", "torus", "mesh"):
            if ident in objects:
                raise ValueError("duplicate object id: " + ident)
            obj = create(op, operation)
            obj.name = ident
            objects[ident] = obj
        elif op == "duplicate":
            if ident in objects:
                raise ValueError("duplicate object id: " + ident)
            src = objects[operation["source"]]
            obj = src.copy()
            if not operation.get("linked", False):
                obj.data = src.data.copy()
            obj.name = ident
            bpy.context.collection.objects.link(obj)
            objects[ident] = obj
        elif op in ("transform", "keyframe"):
            transform(objects[ident], operation)
        elif op == "convert":
            obj = objects[ident]
            bpy.context.view_layer.objects.active = obj
            bpy.ops.object.select_all(action="DESELECT")
            obj.select_set(True)
            if bpy.ops.object.convert(target="MESH", keep_original=False) != {"FINISHED"}:
                raise RuntimeError(operation)
        elif op == "make_single_user":
            obj = objects[ident]
            bpy.context.view_layer.objects.active = obj
            bpy.ops.object.select_all(action="DESELECT")
            obj.select_set(True)
            if bpy.ops.object.make_single_user(obdata=True) != {"FINISHED"}:
                raise RuntimeError(operation)
        elif op == "origin":
            obj = objects[ident]
            bpy.context.view_layer.objects.active = obj
            bpy.ops.object.select_all(action="DESELECT")
            obj.select_set(True)
            modes = {"geometry": "ORIGIN_GEOMETRY", "geometry_to_origin": "GEOMETRY_ORIGIN",
                     "surface_mass": "ORIGIN_CENTER_OF_MASS", "volume_mass": "ORIGIN_CENTER_OF_VOLUME",
                     "cursor": "ORIGIN_CURSOR"}
            if operation["mode"] == "cursor":
                bpy.context.scene.cursor.location = operation["point"]
            if bpy.ops.object.origin_set(type=modes[operation["mode"]]) != {"FINISHED"}:
                raise RuntimeError(operation)
        elif op == "remove":
            obj = objects.pop(ident)
            bpy.ops.object.select_all(action="DESELECT")
            obj.select_set(True)
            bpy.context.view_layer.objects.active = obj
            bpy.ops.object.delete()
        elif op == "separate":
            obj = objects[ident]
            before = set(bpy.data.objects)
            bpy.context.view_layer.objects.active = obj
            bpy.ops.object.mode_set(mode="EDIT")
            bpy.ops.mesh.select_all(action="SELECT")
            if bpy.ops.mesh.separate(type="LOOSE") != {"FINISHED"}:
                raise RuntimeError(operation)
            bpy.ops.object.mode_set(mode="OBJECT")
            created = sorted({o for o in bpy.data.objects} - before, key=lambda o: o.name)
            if len(created) != len(operation["ids"]):
                raise RuntimeError(f"separate made {len(created)} objects")
            for new_id, part in zip(operation["ids"], created):
                part.name = new_id
                objects[new_id] = part
        elif op == "join":
            obj = objects[ident]
            bpy.context.view_layer.objects.active = obj
            bpy.ops.object.select_all(action="DESELECT")
            obj.select_set(True)
            for other in operation["objects"]:
                objects[other].select_set(True)
            if bpy.ops.object.join() != {"FINISHED"}:
                raise RuntimeError(operation)
            for other in operation["objects"]:
                del objects[other]
        elif op == "apply_transform":
            obj = objects[ident]
            bpy.context.view_layer.objects.active = obj
            bpy.ops.object.select_all(action="DESELECT")
            obj.select_set(True)
            result = bpy.ops.object.transform_apply(
                location=operation.get("location", True),
                rotation=operation.get("rotation", True),
                scale=operation.get("scale", True))
            if result != {"FINISHED"}:
                raise RuntimeError(operation)
        elif op == "clear_transform":
            obj = objects[ident]
            bpy.context.view_layer.objects.active = obj
            bpy.ops.object.select_all(action="DESELECT")
            obj.select_set(True)
            for field, fn in (("location", bpy.ops.object.location_clear),
                              ("rotation", bpy.ops.object.rotation_clear),
                              ("scale", bpy.ops.object.scale_clear)):
                if operation.get(field, True) and fn() != {"FINISHED"}:
                    raise RuntimeError(operation)
        elif op in ("array", "mirror", "solidify", "subdivision", "boolean"):
            modifier(objects, op, operation)
        elif op in ("extrude", "inset", "bevel", "subdivide", "delete", "merge"):
            edit(objects[ident].data, op, operation)
        elif op == "parent":
            obj = objects[ident]
            parent = objects[operation["parent"]]
            obj.parent = parent
        elif op == "parent_clear":
            obj = objects[ident]
            bpy.context.view_layer.objects.active = obj
            bpy.ops.object.select_all(action="DESELECT")
            obj.select_set(True)
            types = {"clear": "CLEAR", "keep_transform": "CLEAR_KEEP_TRANSFORM",
                     "clear_inverse": "CLEAR_INVERSE"}
            if bpy.ops.object.parent_clear(type=types[operation["mode"]]) != {"FINISHED"}:
                raise RuntimeError(operation)
        else:
            raise ValueError("unknown operation: " + str(op))

    # Setting the UI preference alone does not affect scripted key insertion.
    for obj in objects.values():
        anim = obj.animation_data
        if anim and anim.action:
            for layer in anim.action.layers:
                for strip in layer.strips:
                    for curve in strip.channelbag(anim.action_slot).fcurves:
                        for key in curve.keyframe_points:
                            key.interpolation = "LINEAR"
                        curve.update()

    results = []
    for request in case["inspect"]:
        ident = request["id"]
        obj = objects[ident]
        frame = int(request["frame"])
        bpy.context.scene.frame_set(frame)
        bpy.context.view_layer.update()
        obj = obj.evaluated_get(bpy.context.evaluated_depsgraph_get())
        outputs = request["outputs"]
        result = {"id": ident, "frame": frame}
        data = obj.data
        if "counts" in outputs:
            result["counts"] = {"vertices": len(data.vertices), "edges": len(data.edges),
                                "faces": len(data.polygons)}
        if "normals" in outputs:
            result["normals"] = [vector(face.normal) for face in data.polygons]
        if "attributes" in outputs:
            # Read back only the named input layers, not internal evaluated fields.
            source = next(item for item in case["operations"] if item["id"] == ident)
            result["attributes"] = []
            for attr in source["attributes"]:
                layer = data.attributes[attr["name"]]
                result["attributes"].append(dict(name=layer.name, domain=layer.domain.lower(),
                                                 values=[v.value for v in layer.data]))
        if "uvs" in outputs:
            result["uvs"] = [vector(loop.uv) for loop in data.uv_layers.active.data]
        if "area" in outputs:
            result["area"] = sum(face.area for face in data.polygons)
        if "volume" in outputs:
            bm = bmesh.new()
            bm.from_mesh(data)
            result["volume"] = abs(bm.calc_volume(signed=True))
            bm.free()
        if "mesh" in outputs:
            # Canonical vertex indices are coordinate-lexicographic. Edges are
            # normalized and sorted; face cycles retain Blender's raw winding.
            coords = [tuple(vector(v.co)) for v in obj.data.vertices]
            ordered = sorted(range(len(coords)), key=lambda i: coords[i])
            remap = {old: new for new, old in enumerate(ordered)}
            result["mesh"] = {
                "vertices": [list(coords[i]) for i in ordered],
                "edges": sorted([sorted((remap[e.vertices[0]], remap[e.vertices[1]])) for e in obj.data.edges]),
                "faces": [[remap[i] for i in poly.vertices] for poly in obj.data.polygons],
            }
        if "world_matrix" in outputs:
            matrix = obj.matrix_world
            result["world_matrix"] = [[float(matrix[r][c]) for c in range(4)] for r in range(4)]
        if "world_bounds" in outputs:
            corners = [obj.matrix_world @ Vector(corner) for corner in obj.bound_box]
            result["world_bounds"] = [
                [float(min(c[i] for c in corners)) for i in range(3)],
                [float(max(c[i] for c in corners)) for i in range(3)],
            ]
        results.append(result)

    outdir.mkdir(parents=True, exist_ok=True)
    artifact = {"version": 1, "results": results}
    adapter_bytes = Path(__file__).read_bytes()
    manifest = {
        "blender": bpy.app.version_string,
        "build": bpy.app.build_hash.decode("utf-8", "replace") if isinstance(bpy.app.build_hash, bytes) else str(bpy.app.build_hash),
        "case_sha256": hashlib.sha256(case_bytes).hexdigest(),
        "adapter_sha256": hashlib.sha256(adapter_bytes).hexdigest(),
        "platform": platform.platform(),
    }
    (outdir / "result.json").write_text(json.dumps(artifact, sort_keys=True, indent=2) + "\n")
    (outdir / "manifest.json").write_text(json.dumps(manifest, sort_keys=True, indent=2) + "\n")


main()
