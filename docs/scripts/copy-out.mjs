import { cp, mkdir, rm } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';
import path from 'node:path';

const here = path.dirname(fileURLToPath(import.meta.url));
const out = path.resolve(here, '../out');
const target = path.resolve(here, '../../zig-out/docs');

await mkdir(path.dirname(target), { recursive: true });
await rm(target, { recursive: true, force: true });
await cp(out, target, { recursive: true });
console.log(`Exported Fumadocs site to ${path.relative(process.cwd(), target)}`);
