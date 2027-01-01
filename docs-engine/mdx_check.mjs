// Compile MDX files with the docs site's own compiler. Usage: node mdx_check.mjs DOCS_DIR FILE...
import { createRequire } from 'node:module';
import { realpathSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const [docs, ...files] = process.argv.slice(2);
let compile;
try {
  const site = createRequire(join(realpathSync(docs), 'package.json'));
  let path;
  try { path = site.resolve('@mdx-js/mdx'); } catch {
    path = createRequire(site.resolve('fumadocs-mdx')).resolve('@mdx-js/mdx');
  }
  ({ compile } = await import(pathToFileURL(path)));
} catch (error) {
  console.error(`MDX compiler unavailable (run npm --prefix docs ci): ${error.message}`);
  process.exit(2);
}
for (const file of files) {
  try {
    const text = readFileSync(file, 'utf8').replace(/^---\n[\s\S]*?\n---\n/, '');
    await compile(text);
  } catch (error) {
    console.error(`${file.split('/').pop()}: ${error.message}`);
    process.exitCode = 1;
  }
}
