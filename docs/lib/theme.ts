// Turns theme.json into CSS. Kept free of imports so Node can test it directly.

export const presets = {
  tide: { light: '#0b6e75', dark: '#5cc4cc', backgroundLight: '#fcfcfa', backgroundDark: '#121416' },
  ember: { light: '#b23c17', dark: '#ff9466', backgroundLight: '#fffcfa', backgroundDark: '#171311' },
  moss: { light: '#39702f', dark: '#93cc82', backgroundLight: '#fbfcf9', backgroundDark: '#111511' },
  iris: { light: '#5646c4', dark: '#aca1ff', backgroundLight: '#fcfcff', backgroundDark: '#121219' },
  rose: { light: '#b02a5b', dark: '#ff8fb3', backgroundLight: '#fffbfc', backgroundDark: '#181215' },
  mono: { light: '#1c1d1f', dark: '#f2f2f0', backgroundLight: '#ffffff', backgroundDark: '#0c0c0d' },
};

const fontStacks: Record<string, string> = {
  system: "ui-sans-serif, system-ui, -apple-system, 'Segoe UI', Roboto, 'Helvetica Neue', sans-serif",
  serif: "'Iowan Old Style', 'Palatino Linotype', Palatino, Charter, Georgia, serif",
  rounded: "ui-rounded, 'SF Pro Rounded', 'Hiragino Maru Gothic ProN', Quicksand, Nunito, system-ui, sans-serif",
  mono: "ui-monospace, 'SF Mono', 'JetBrains Mono', 'Cascadia Code', Menlo, Consolas, monospace",
};
const corners = { none: 0, small: 0.5, medium: 1, large: 1.7 };
const widths = { narrow: 720, normal: 820, wide: 1000 };

export type Font = string | { family: string; source?: string };
export interface ThemeConfig {
  $schema?: string;
  name?: string;
  preset?: string;
  colors?: { primary?: string; dark?: string; backgroundLight?: string; backgroundDark?: string };
  fonts?: { heading?: Font; body?: Font; code?: Font };
  corners?: string;
  width?: string;
  appearance?: { default?: string; toggle?: boolean };
  logo?: string | { light: string; dark: string };
  favicon?: string;
  links?: { text: string; url: string }[];
}

function fail(field: string, problem: string): never {
  throw new Error(`docs/theme.json: ${field} ${problem}`);
}

function pick<T extends object>(options: T, value: string, field: string): T[keyof T] {
  if (!Object.hasOwn(options, value)) {
    fail(field, `is "${value}"; choose one of ${Object.keys(options).join(', ')}`);
  }
  return options[value as keyof T];
}

function onlyKeys(value: unknown, allowed: string[], field: string) {
  if (value === undefined) return;
  if (typeof value !== 'object' || value === null || Array.isArray(value)) fail(field, 'must be an object');
  for (const key of Object.keys(value)) {
    if (!allowed.includes(key)) fail(field, `has an unknown setting "${key}"; it accepts ${allowed.join(', ')}`);
  }
}

function text(value: unknown, field: string): string {
  if (typeof value !== 'string' || !value.trim()) fail(field, 'must be non-empty text');
  return value;
}

// These end up inside a style element, so nothing may close a value or the tag.
function cssText(value: unknown, field: string): string {
  const result = text(value, field);
  if (/[{};<>\\\n]/.test(result)) fail(field, 'contains characters that are not allowed');
  return result;
}

function link(value: unknown, field: string): string {
  const result = text(value, field);
  if (!/^(\/(?!\/)|https?:\/\/)/.test(result)) fail(field, 'must start with /, https:// or http://');
  return result;
}

function hex(value: unknown, field: string): string {
  if (typeof value !== 'string' || !/^#([0-9a-f]{3}|[0-9a-f]{6})$/i.test(value)) {
    fail(field, 'must be a hex color such as "#0b6e75"');
  }
  return value.length === 4 ? '#' + [...value.slice(1)].map((c) => c + c).join('') : value.toLowerCase();
}

const channels = (color: string) => [1, 3, 5].map((i) => parseInt(color.slice(i, i + 2), 16));

/** `amount` of `over` mixed into `base`. */
export function mix(base: string, over: string, amount: number): string {
  const top = channels(over);
  return '#' + channels(base)
    .map((c, i) => Math.round(c + (top[i] - c) * amount).toString(16).padStart(2, '0'))
    .join('');
}

function luminance(color: string): number {
  const [r, g, b] = channels(color).map((c) => {
    const v = c / 255;
    return v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4;
  });
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

export function contrast(a: string, b: string): number {
  const [low, high] = [luminance(a), luminance(b)].sort((x, y) => x - y);
  return (high + 0.05) / (low + 0.05);
}

function palette(wanted: string, background: string, dark: boolean) {
  const foreground = dark ? '#e7e7e4' : '#1c1d1f';
  const surface = (amount: number) => mix(background, foreground, amount);
  const card = surface(0.028);
  // Keep the accent readable as text, including on the tinted current page in the sidebar.
  let primary = wanted;
  for (let step = 1; step <= 20 && contrast(primary, mix(card, primary, 0.1)) < 4.5; step++) {
    primary = mix(wanted, dark ? '#ffffff' : '#000000', step / 20);
  }
  return {
    background,
    foreground,
    card,
    'card-foreground': foreground,
    popover: dark ? surface(0.04) : background,
    'popover-foreground': foreground,
    muted: surface(0.055),
    'muted-foreground': surface(0.7),
    secondary: surface(0.055),
    'secondary-foreground': foreground,
    border: surface(0.13),
    primary,
    'primary-foreground': contrast(primary, '#ffffff') >= contrast(primary, '#101214') ? '#ffffff' : '#101214',
    accent: mix(background, primary, dark ? 0.14 : 0.1),
    'accent-foreground': foreground,
    ring: primary,
  };
}

export function resolveTheme(config: ThemeConfig, basePath = '') {
  onlyKeys(
    config,
    ['$schema', 'name', 'preset', 'colors', 'fonts', 'corners', 'width', 'appearance', 'logo', 'favicon', 'links'],
    'the file',
  );
  onlyKeys(config.colors, ['primary', 'dark', 'backgroundLight', 'backgroundDark'], 'colors');
  onlyKeys(config.fonts, ['heading', 'body', 'code'], 'fonts');
  onlyKeys(config.appearance, ['default', 'toggle'], 'appearance');

  const asset = (path: string) => (path.startsWith('/') ? basePath + path : path);
  const preset = pick(presets, config.preset ?? 'tide', 'preset');
  const custom = config.colors ?? {};
  const color = (key: keyof typeof custom, fallback: string) =>
    custom[key] === undefined ? fallback : hex(custom[key], `colors.${key}`);

  const primary = color('primary', preset.light);
  const backgroundLight = color('backgroundLight', preset.backgroundLight);
  const backgroundDark = color('backgroundDark', preset.backgroundDark);
  if (luminance(backgroundLight) < 0.6) fail('colors.backgroundLight', 'is too dark for dark text');
  if (luminance(backgroundDark) > 0.05) fail('colors.backgroundDark', 'is too light for light text');
  const light = palette(primary, backgroundLight, false);
  const dark = palette(color('dark', custom.primary ? primary : preset.dark), backgroundDark, true);

  const faces: string[] = [];
  const font = (value: Font | undefined, fallback: string, field: string) => {
    if (value === undefined) return fallback;
    if (typeof value === 'string') {
      return Object.hasOwn(fontStacks, value) ? fontStacks[value] : `${cssText(value, field)}, ${fallback}`;
    }
    onlyKeys(value, ['family', 'source'], field);
    const family = `'${cssText(value.family, `${field}.family`).replaceAll("'", '')}'`;
    if (value.source !== undefined) {
      const source = link(cssText(value.source, `${field}.source`), `${field}.source`);
      if (/["\s]/.test(source)) fail(`${field}.source`, 'must not contain quotes or spaces');
      faces.push(`@font-face{font-family:${family};src:url("${asset(source)}");font-weight:100 900;font-display:swap}`);
    }
    return `${family}, ${fallback}`;
  };
  const body = font(config.fonts?.body, fontStacks.system, 'fonts.body');
  const heading = font(config.fonts?.heading, body, 'fonts.heading');
  const code = font(config.fonts?.code, fontStacks.mono, 'fonts.code');

  const scale = pick(corners, config.corners ?? 'medium', 'corners');
  const width = pick(widths, config.width ?? 'normal', 'width');
  const vars = (values: Record<string, string>) =>
    Object.entries(values).map(([key, value]) => `--color-fd-${key}:${value}`).join(';');
  const radii = Object.entries({ sm: 0.25, md: 0.375, lg: 0.5, xl: 0.65 })
    .map(([key, size]) => `--radius-${key}:${+(size * scale).toFixed(3)}rem`)
    .join(';');

  const appearance = config.appearance?.default ?? 'system';
  pick({ system: 1, light: 1, dark: 1 }, appearance, 'appearance.default');
  const toggle = config.appearance?.toggle ?? true;
  if (typeof toggle !== 'boolean') fail('appearance.toggle', 'must be true or false');

  let logo: { light: string; dark: string } | undefined;
  if (typeof config.logo === 'string') {
    const path = asset(link(config.logo, 'logo'));
    logo = { light: path, dark: path };
  } else if (config.logo !== undefined) {
    onlyKeys(config.logo, ['light', 'dark'], 'logo');
    logo = { light: asset(link(config.logo.light, 'logo.light')), dark: asset(link(config.logo.dark, 'logo.dark')) };
  }

  const mark =
    `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none"><rect width="24" height="24" rx="6" fill="${light.primary}"/>` +
    `<path d="M6.5 8l4 4-4 4M12.5 16.5h5" stroke="${light['primary-foreground']}" stroke-width="2.2" stroke-linecap="round" stroke-linejoin="round"/></svg>`;

  if (config.links !== undefined && !Array.isArray(config.links)) fail('links', 'must be a list');
  return {
    name: config.name === undefined ? 'Cinnamon' : text(config.name, 'name'),
    light,
    dark,
    appearance: appearance as 'system' | 'light' | 'dark',
    toggle,
    logo,
    favicon:
      config.favicon === undefined
        ? `data:image/svg+xml,${encodeURIComponent(mark)}`
        : asset(link(config.favicon, 'favicon')),
    links: (config.links ?? []).map((item, i) => {
      onlyKeys(item, ['text', 'url'], `links[${i}]`);
      return { text: text(item.text, `links[${i}].text`), url: link(item.url, `links[${i}].url`) };
    }),
    // `html:root` outranks the stock palette wherever the two stylesheets land.
    css: [
      ...new Set(faces),
      `html:root{${vars(light)};${radii};--font-sans:${body};--font-mono:${code};--docs-font-heading:${heading};--docs-width:${width}px}`,
      `html.dark:root,html.dark #nd-sidebar{${vars(dark)}}`,
    ].join('\n'),
  };
}
