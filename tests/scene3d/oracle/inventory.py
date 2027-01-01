"""Record public metadata for prioritizing new probes; do not execute operators."""
import json
from pathlib import Path
import sys

import bpy


def properties(rna):
    return {p.identifier: p.type for p in rna.properties if p.identifier != 'rna_type'}


def parameters(rna):
    result = {}
    for p in rna.properties:
        if p.identifier == 'rna_type' or p.is_readonly:
            continue
        spec = dict(type=p.type, required=p.is_required)
        if p.type in ('INT', 'FLOAT'):
            spec.update(min=p.hard_min, max=p.hard_max)
            if p.array_length:
                spec['length'] = p.array_length
        elif p.type == 'ENUM':
            spec.update(choices=[item.identifier for item in p.enum_items_static if item.identifier],
                        flags=p.is_enum_flag)
        result[p.identifier] = spec
    return result


def main(out):
    operators = {}
    ranges = {}
    for namespace in dir(bpy.ops):
        group = getattr(bpy.ops, namespace)
        for name in dir(group):
            rna = getattr(group, name).get_rna_type()
            key = f'{namespace}.{name}'
            operators[key] = properties(rna)
            ranges[key] = parameters(rna)
    types = {}
    domains = {'modifiers': bpy.types.Modifier, 'constraints': bpy.types.Constraint,
               'nodes': bpy.types.Node, 'sockets': bpy.types.NodeSocket}
    families = {key: [] for key in domains}
    for name in dir(bpy.types):
        cls = getattr(bpy.types, name)
        if not isinstance(cls, type) or not hasattr(cls, 'bl_rna'):
            continue
        types[name] = properties(cls.bl_rna)
        for key, base in domains.items():
            if issubclass(cls, base) and cls is not base:
                families[key].append(name)
                ranges[name] = parameters(cls.bl_rna)
    report = dict(version=2, parameter_metadata=ranges, blender=bpy.app.version_string, build=bpy.app.build_hash.decode(),
                  operators=operators, types=types, families=families)
    out.parent.mkdir(exist_ok=True, parents=True)
    out.write_text(json.dumps(report, indent=2, sort_keys=True) + '\n')
    print(f'{len(operators)} operators; {len(types)} RNA types. Discovery only, not coverage.')


if __name__ == '__main__':
    main(Path(sys.argv[sys.argv.index('--') + 1]))
