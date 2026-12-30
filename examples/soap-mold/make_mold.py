#!/usr/bin/env python3
"""Build a one-piece rounded soap mold as a faceted STEP solid (millimetres)."""
import argparse
from collections import Counter
from math import cos, hypot, pi, sin
from pathlib import Path
from tempfile import NamedTemporaryFile
from time import sleep

# (width, depth, corner radius, elevation), traversed from the base,
# up the outside, across the rim, then down and into the cavity floor.
OUTSIDE = [(92, 64, 10, 0), (96, 68, 12, 2), (96, 68, 12, 28)]
CAVITY = [(76, 48, 10, 28), (72.5, 44.5, 8.25, 7), (70.5, 42.5, 7.25, 5)]
RIMMED = [(88, 60, 10, 0), (90, 62, 11, 1), (90, 62, 11, 22),
          (92, 64, 12, 24), (96, 68, 14, 26), (96, 68, 14, 28)]
PROFILES = {
    'blank': OUTSIDE,
    'cavity': OUTSIDE + CAVITY,
    'finished': RIMMED + [(78, 50, 11, 28), (76, 48, 10, 27)] + CAVITY[1:],
}


def rounded(w, d, r, z):
    for quarter, (sx, sy) in enumerate(((1, 1), (-1, 1), (-1, -1), (1, -1))):
        for i in range(9):
            angle = (quarter + i / 8) * pi / 2
            yield sx * (w / 2 - r) + r * cos(angle), sy * (d / 2 - r) + r * sin(angle), z


def surface(profile):
    rings = [list(rounded(*section)) for section in profile]
    n = len(rings[0])
    vertices = [v for ring in rings for v in ring]
    faces = [(0, i + 1, i) for i in range(1, n - 1)]
    for ring in range(len(rings) - 1):
        for i in range(n):
            a, b = ring * n + i, ring * n + (i + 1) % n
            c, d = b + n, a + n
            faces.extend(((a, b, c), (a, c, d)))
    floor = (len(rings) - 1) * n
    faces.extend((floor, floor + i, floor + i + 1) for i in range(1, n - 1))
    return vertices, faces


def sub(a, b):
    return tuple(x - y for x, y in zip(a, b))


def cross(a, b):
    x, y, z = a
    u, v, w = b
    return y*w-z*v, z*u-x*w, x*v-y*u


def dot(a, b):
    return sum(x*y for x, y in zip(a, b))


def check(vertices, faces):
    edges = Counter((a, b) for f in faces for a, b in zip(f, f[1:] + f[:1]))
    assert all(n == 1 and edges[b, a] == 1 for (a, b), n in edges.items())
    assert len(vertices) - len(edges) // 2 + len(faces) == 2
    volume = sum(dot(vertices[a], cross(vertices[b], vertices[c])) for a, b, c in faces) / 6
    assert volume > 0, 'outward orientation or positive volume lost'
    return volume


def step(vertices, triangles):
    records = []

    def add(expr):
        ref = f'#{len(records) + 1}'
        records.append(f'{ref}={expr};')
        return ref

    def triple(v):
        return ','.join(f'{x:.9f}' for x in v)

    points = [add(f"CARTESIAN_POINT('',({triple(v)}))") for v in vertices]
    faces = []
    for a, b, c in triangles:
        vec = sub(vertices[b], vertices[a])
        normal = cross(vec, sub(vertices[c], vertices[a]))
        assert hypot(*normal) > 1e-6, 'degenerate triangle'
        n = add(f"DIRECTION('',({triple(x / hypot(*normal) for x in normal)}))")
        u = add(f"DIRECTION('',({triple(x / hypot(*vec) for x in vec)}))")
        axis = add(f"AXIS2_PLACEMENT_3D('',{points[a]},{n},{u})")
        plane = add(f"PLANE('',{axis})")
        loop = add(f"POLY_LOOP('',({points[a]},{points[b]},{points[c]}))")
        bound = add(f"FACE_OUTER_BOUND('',{loop},.T.)")
        faces.append(add(f"FACE_SURFACE('',({bound}),{plane},.T.)"))
    shell = add(f"CLOSED_SHELL('',({','.join(faces)}))")
    solid = add(f"FACETED_BREP('Soap mold',{shell})")
    length = add("(LENGTH_UNIT()NAMED_UNIT(*)SI_UNIT(.MILLI.,.METRE.))")
    angle = add("(NAMED_UNIT(*)PLANE_ANGLE_UNIT()SI_UNIT($,.RADIAN.))")
    steradian = add("(NAMED_UNIT(*)SI_UNIT($,.STERADIAN.)SOLID_ANGLE_UNIT())")
    context = add(f"(GEOMETRIC_REPRESENTATION_CONTEXT(3)GLOBAL_UNIT_ASSIGNED_CONTEXT(({length},{angle},{steradian}))REPRESENTATION_CONTEXT('','3D'))")
    shape = add(f"FACETED_BREP_SHAPE_REPRESENTATION('Soap mold',({solid}),{context})")
    application = add("APPLICATION_CONTEXT('core data for automotive mechanical design processes')")
    add(f"APPLICATION_PROTOCOL_DEFINITION('international standard','automotive_design',2000,{application})")
    product_context = add(f"PRODUCT_CONTEXT('',{application},'mechanical')")
    product = add(f"PRODUCT('soap-mold','Soap mold','',({product_context}))")
    formation = add(f"PRODUCT_DEFINITION_FORMATION('1','',{product})")
    design = add(f"PRODUCT_DEFINITION_CONTEXT('part definition',{application},'design')")
    part = add(f"PRODUCT_DEFINITION('design','',{formation},{design})")
    definition = add(f"PRODUCT_DEFINITION_SHAPE('','',{part})")
    add(f"SHAPE_DEFINITION_REPRESENTATION({definition},{shape})")
    color = add("COLOUR_RGB('Sea glass',0.28,0.69,0.64)")
    fill_color = add(f"FILL_AREA_STYLE_COLOUR('',{color})")
    fill_area = add(f"FILL_AREA_STYLE('',({fill_color}))")
    surface_fill = add(f"SURFACE_STYLE_FILL_AREA({fill_area})")
    side = add(f"SURFACE_SIDE_STYLE('',({surface_fill}))")
    usage = add(f"SURFACE_STYLE_USAGE(.BOTH.,{side})")
    assignment = add(f"PRESENTATION_STYLE_ASSIGNMENT(({usage}))")
    styled = add(f"STYLED_ITEM('',({assignment}),{solid})")
    add(f"MECHANICAL_DESIGN_GEOMETRIC_PRESENTATION_REPRESENTATION('',({styled}),{context})")
    return '\n'.join([
        'ISO-10303-21;', 'HEADER;', "FILE_DESCRIPTION(('Faceted one-piece soap mold'),'2;1');",
        "FILE_NAME('soap-mold.step','2025-01-01T00:00:00',(''),(''),'Cinnamon','Cinnamon','');",
        "FILE_SCHEMA(('AUTOMOTIVE_DESIGN'));", 'ENDSEC;', 'DATA;', *records,
        'ENDSEC;', 'END-ISO-10303-21;', '',
    ])


def save(stage, path):
    vertices, faces = surface(PROFILES[stage])
    volume = check(vertices, faces)
    with NamedTemporaryFile(mode='w', encoding='ascii', dir=path.parent, delete=False) as tmp:
        tmp.write(step(vertices, faces))
    Path(tmp.name).replace(path)
    print(f'{stage}: {len(faces)} faces; closed, consistently oriented shell; {volume / 1000:.1f} cm³ of material', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('stage', choices=(*PROFILES, 'replay'))
    parser.add_argument('path', type=Path)
    parser.add_argument('--delay', type=float, default=2.5, help='seconds between updates in replay')
    args = parser.parse_args()
    if args.delay < 0:
        parser.error('--delay must be nonnegative')
    for i, stage in enumerate(PROFILES if args.stage == 'replay' else (args.stage,)):
        if i:
            sleep(args.delay)
        save(stage, args.path)


if __name__ == '__main__':
    main()
