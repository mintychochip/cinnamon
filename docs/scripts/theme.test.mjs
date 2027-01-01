import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import { contrast, mix, presets, resolveTheme } from '../lib/theme.ts';

const readable = (theme) => {
  for (const mode of [theme.light, theme.dark]) {
    for (const surface of [mode.background, mode.card, mix(mode.card, mode.primary, 0.1)]) {
      assert.ok(contrast(mode.primary, surface) >= 4.5, `${mode.primary} on ${surface}`);
    }
    assert.ok(contrast(mode['muted-foreground'], mode.muted) >= 4.5);
    assert.ok(contrast(mode['primary-foreground'], mode.primary) >= 4.5);
  }
};

test('every preset is readable and keeps its own accent', () => {
  for (const [name, preset] of Object.entries(presets)) {
    const theme = resolveTheme({ preset: name });
    readable(theme);
    assert.equal(theme.light.primary, preset.light, name);
    assert.equal(theme.dark.primary, preset.dark, name);
  }
});

test('one brand color is enough, and hard ones are adjusted', () => {
  for (const primary of ['#ffee00', '#00f', '#808080', '#ffffff', '#000000']) readable(resolveTheme({ colors: { primary } }));
});

test('fonts, corners, width and asset paths reach the output', () => {
  const theme = resolveTheme(
    { fonts: { heading: 'serif', body: { family: 'Inter', source: '/fonts/inter.woff2' } }, corners: 'none', width: 'wide', logo: '/logo.svg' },
    '/sairen',
  );
  assert.match(theme.css, /--docs-font-heading:'Iowan/);
  assert.match(theme.css, /src:url\("\/sairen\/fonts\/inter\.woff2"\)/);
  assert.match(theme.css, /--radius-lg:0rem/);
  assert.match(theme.css, /--docs-width:1000px/);
  assert.equal(theme.logo.dark, '/sairen/logo.svg');
});

test('mistakes name the setting', () => {
  const bad = (config, message) => assert.throws(() => resolveTheme(config), message);
  bad({ preset: 'tied' }, /preset is "tied"; choose one of tide/);
  bad({ colours: {} }, /unknown setting "colours"/);
  bad({ colors: { primary: 'teal' } }, /colors\.primary must be a hex color/);
  bad({ colors: { backgroundLight: '#222222' } }, /backgroundLight is too dark/);
  bad({ fonts: { body: 'x;}</style>' } }, /fonts\.body contains characters/);
  bad({ links: [{ text: 'x', url: 'javascript:alert(1)' }] }, /links\[0\]\.url must start/);
});

test('the schema lists the same presets, and theme.json is valid', () => {
  const load = (name) => JSON.parse(readFileSync(new URL(`../${name}`, import.meta.url), 'utf8'));
  assert.deepEqual(load('theme.schema.json').properties.preset.enum, Object.keys(presets));
  resolveTheme(load('theme.json'));
});
