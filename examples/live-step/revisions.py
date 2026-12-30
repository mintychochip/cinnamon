#!/usr/bin/env python3
"""Replace one STEP file with successive drafts of a small model. No CAD dependencies."""
import argparse
from math import cos, pi, sin
from pathlib import Path
from tempfile import NamedTemporaryFile
from time import sleep


def box(x, y, z, w, d, h):
    return [(x, y), (x+w, y), (x+w, y+d), (x, y+d)], z, h


def cylinder(x, y, z, radius, h):
    return [(x+radius*cos(i*pi/12), y+radius*sin(i*pi/12)) for i in range(24)], z, h


SHELL = [box(0, 0, 0, 58, 44, 4), box(0, 0, 4, 58, 3, 16),
         box(0, 41, 4, 58, 3, 16), box(0, 3, 4, 3, 38, 16), box(55, 3, 4, 3, 38, 16)]


MODELS = {
    'bracket': [
        ('Blank', [box(0, 0, 0, 60, 38, 6)]),
        ('Upright', [box(0, 0, 0, 60, 38, 6), box(0, 0, 6, 60, 6, 28)]),
        ('Stiffened', [box(0, 0, 0, 60, 38, 6), box(0, 0, 6, 60, 6, 28),
                       box(4, 6, 6, 5, 22, 14), box(51, 6, 6, 5, 22, 14)]),
    ],
    'enclosure': [
        ('Floor', [box(0, 0, 0, 58, 44, 4)]),
        ('Open shell', SHELL),
        ('Lid fitted', [*SHELL, box(-2, -2, 20, 62, 48, 3)]),
    ],
    'knob': [
        ('Hub', [cylinder(0, 0, 0, 13, 11)]),
        ('Flange', [cylinder(0, 0, 0, 21, 4), cylinder(0, 0, 4, 13, 13)]),
        ('Grip added', [cylinder(0, 0, 0, 21, 4), cylinder(0, 0, 4, 13, 13),
                        box(-17, -5, 17, 34, 10, 6)]),
    ],
}


def step(bodies):
    """Write each extrusion as a faceted BREP shell; millimetre coordinates."""
    entities = []

    def add(expr):
        ref = f'#{len(entities)+1}'
        entities.append(f'{ref}={expr};')
        return ref

    solids = []
    for profile, z, h in bodies:
        def ring(height):
            return [add(f"CARTESIAN_POINT('',({x:.6f},{y:.6f},{height:.6f}))") for x, y in profile]

        bottom, top = ring(z), ring(z+h)
        polygons = [bottom[::-1], top]
        for i in range(len(profile)):
            j = (i + 1) % len(profile)
            polygons.append([bottom[i], bottom[j], top[j], top[i]])
        faces = []
        for points in polygons:
            loop = add(f"POLY_LOOP('',({','.join(points)}))")
            bound = add(f"FACE_OUTER_BOUND('',{loop},.T.)")
            faces.append(add(f"FACE('',({bound}))"))
        shell = add(f"CLOSED_SHELL('',({','.join(faces)}))")
        solids.append(add(f"FACETED_BREP('',{shell})"))
    context = add("(GEOMETRIC_REPRESENTATION_CONTEXT(3) REPRESENTATION_CONTEXT('',''))")
    add(f"FACETED_BREP_SHAPE_REPRESENTATION('',({','.join(solids)}),{context})")
    return '\n'.join([
        'ISO-10303-21;', 'HEADER;', "FILE_DESCRIPTION(('Cinnamon live STEP demo'),'2;1');",
        "FILE_NAME('demo.step','2025-01-01T00:00:00',(''),(''),'Cinnamon','Cinnamon','');",
        "FILE_SCHEMA(('AUTOMOTIVE_DESIGN'));", 'ENDSEC;', 'DATA;', *entities,
        'ENDSEC;', 'END-ISO-10303-21;', '',
    ])


def save(path, geometry):
    with NamedTemporaryFile(mode='w', encoding='ascii', dir=path.parent, delete=False) as tmp:
        tmp.write(step(geometry))
    Path(tmp.name).replace(path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('model', choices=MODELS)
    parser.add_argument('path', type=Path, help='STEP file to replace')
    parser.add_argument('--delay', type=float, default=1.5, help='seconds between saves')
    args = parser.parse_args()
    for i, (label, geometry) in enumerate(MODELS[args.model]):
        if i:
            sleep(args.delay)
        save(args.path, geometry)
        print(f'{args.path}: {label}', flush=True)


if __name__ == '__main__':
    main()
