#!/usr/bin/env python3
"""Generate source-derived Fumadocs content and verify command coverage."""
from pathlib import Path
import argparse
import json
import re
import sys

DOCS = Path(__file__).resolve().parents[1]
ROOT = DOCS.parent
OUT = DOCS / 'content' / 'docs'

PAGE_FOR_LINK = {
    'docs/first-session.md': 'your-first-session',
    'docs/providers.md': 'providers',
    'docs/macos.md': 'macos',
    'docs/windows.md': 'windows',
    'docs/settings.md': 'settings',
    'docs/terminal.md': 'using-the-terminal',
    'docs/extending.md': 'skills',
    'docs/how-it-works.md': 'two-tools-and-where-the-turns-go',
    'docs/architecture.md': 'architecture',
    'docs/model-radar.md': 'model-picker-radar',
    'README.md': 'index',
}
SECTION_PAGES = {
    ('docs/settings.md', 'folder-trust'): 'folder-trust',
    ('docs/settings.md', 'sandbox'): 'sandbox',
    ('docs/settings.md', 'settings'): 'settings',
    ('docs/how-it-works.md', 'two-tools-and-where-the-turns-go'): 'two-tools-and-where-the-turns-go',
    ('docs/how-it-works.md', 'task-runtime'): 'task-runtime',
    ('docs/how-it-works.md', 'tool-traces'): 'tool-traces',
    ('docs/how-it-works.md', 'how-it-stays-small'): 'how-it-stays-small',
    ('docs/how-it-works.md', 'measured'): 'measured',
    ('docs/how-it-works.md', 'the-tui-library'): 'the-tui-library',
    ('docs/terminal.md', 'slash-commands'): 'slash-commands',
    ('docs/terminal.md', 'the-prompt'): 'the-prompt',
    ('docs/terminal.md', 'the-transcript'): 'the-transcript',
    ('docs/terminal.md', 'bar-charts'): 'bar-charts',
    ('docs/terminal.md', 'comparison-tables'): 'comparison-tables',
}


def slug(text):
    text = re.sub(r'\[([^]]+)\]\([^)]*\)', r'\1', text)
    text = text.replace('`', '').replace('*', '').replace('[', '').replace(']', '')
    return re.sub(r'[^a-z0-9_ -]', '', text.lower()).strip().replace(' ', '-')


def callouts(text):
    lines = text.splitlines()
    out, i = [], 0
    while i < len(lines):
        match = re.match(r'^> \[!(IMPORTANT|WARNING|NOTE)\]\s*$', lines[i])
        if not match:
            out.append(lines[i])
            i += 1
            continue
        kind = 'warn' if match.group(1) in {'IMPORTANT', 'WARNING'} else 'info'
        out.append(f'<Callout type="{kind}">')
        i += 1
        while i < len(lines) and lines[i].startswith('>'):
            line = lines[i][1:]
            out.append(line[1:] if line.startswith(' ') else line)
            i += 1
        out.append('</Callout>')
    return '\n'.join(out)


def home_link(url):
    if re.match(r'^[a-z][a-z0-9+.-]*:', url):
        return url
    path, separator, fragment = url.partition('#')
    suffix = separator + fragment if separator else ''
    if not path:
        return url
    if path.startswith('docs/content/docs/') and path.endswith('.mdx'):
        return f'./{Path(path).name}{suffix}'
    if path.startswith('docs/public/recordings/'):
        return '/recordings/' + Path(path).name
    normalized = path.removeprefix('./')
    target = SECTION_PAGES.get((normalized, fragment), PAGE_FOR_LINK.get(normalized))
    if target:
        return f'./{target}.mdx{suffix}'
    return f'https://github.com/mintychochip/sairen/blob/main/{normalized}{suffix}'


def generate_home():
    text = (ROOT / 'README.md').read_text()
    lines = text.splitlines()
    assert lines[0].startswith('# ')
    name = lines[0][2:].strip()
    body = '\n'.join(lines[1:]).strip()
    body = re.sub(r'(!?\[[^]]*\])\(([^)\s]+)\)', lambda m: m.group(1) + '(' + home_link(m.group(2)) + ')', body)
    body = callouts(body)
    return f'---\ntitle: "{name}"\ndescription: "A coding agent that runs in your terminal."\n---\n\n' + body + '\n'


def zig_multiline(path, declaration):
    lines = path.read_text().splitlines()
    start = next(i for i, line in enumerate(lines) if line.strip() == declaration)
    out = []
    for line in lines[start + 1:]:
        stripped = line.strip()
        if stripped == ';':
            return out
        if '@import("tools/modeling.zig").usage' in line:
            out.extend(zig_multiline(ROOT / 'src/tools/modeling.zig', 'pub const usage ='))
            continue
        marker = line.lstrip()
        if marker.startswith('\\\\'):
            out.append(marker[2:])
        elif out:
            raise ValueError(f'unrecognized concatenation in {path}: {line}')
    raise ValueError(f'unclosed multiline string in {path}')


COMMAND_NOTES = (
    ('cin login [provider] [--manual]', 'Sign in to a provider account'),
    ('cin login <provider> --api-key', 'Save an API key from stdin or an env var'),
    ('cin logout', 'Remove saved credentials, list providers or list models'),
    ('cin usage', 'Show remaining plan limits or local token history'),
    ('cin trace analyze', 'Summarize tool calls across recent tasks'),
    ('cin trace list', 'List recorded task runs'),
    ('cin trace replay', 'Show a timeline of a run and where it lost time'),
    ('cin trace capture', 'Export a run or JSONL trace as a JSON fixture'),
    ('cin modes', 'List inference modes or thinking levels'),
    ('cin extensions', 'List loaded extensions and plugins'),
    ('cin acp', 'Run the Agent Client Protocol server on stdio'),
    ('cin watch', 'Open the live run watcher'),
    ('cin browser', 'Install or uninstall the browser extension'),
    ('cin lsp rename', 'Rename a symbol using a language server'),
    ('cin lsp', 'Show or install language servers'),
    ('cin mcp add', 'Register an HTTP or stdio MCP server'),
    ('cin mcp serve', 'Run Cinnamon as an MCP server on stdio'),
    ('cin mcp', 'List or remove configured MCP servers'),
    ('cin modeling tree', 'Inspect, validate, ring-check or build a model'),
    ('cin modeling band', 'Generate a band STEP file or verify against a spec'),
    ('cin modeling diff', 'Compare two models or render annotated dimensions'),
    ('cin modeling section', 'Render a cross-section image or slice mesh'),
    ('cin modeling export', 'Export a model to OBJ, STL, glTF, GLB or USDA'),
    ('cin modeling inspect', 'Inspect model details or render a preview image'),
    ('cin terminal', 'Attach to or open a named terminal'),
    ('cin inbox', 'List agents, check file owners or send agent mail'),
    ('cin settings trust', 'Manage trusted project folders'),
    ('cin settings role', 'Manage model role assignments'),
    ('cin settings', 'List, read, write or unset saved defaults'),
)


def md_table_code(text):
    return '`' + text.replace('|', '\\|') + '`'


def md_table_text(text):
    return text.replace('|', '\\|')


def command_note(line):
    inline_note = ''
    command = line
    note_match = re.match(r'^(.*?)\s{2,}\(([^)]+)\)$', line)
    if note_match:
        command = note_match.group(1)
        inline_note = note_match.group(2)
    for prefix, description in COMMAND_NOTES:
        if command.startswith(prefix):
            if inline_note:
                return command, f'{description}; {inline_note}'
            return command, description
    return command, inline_note


def format_prose_paragraph(lines):
    text = ' '.join(line.strip() for line in lines)
    text = re.sub(r'\s+', ' ', text).strip()
    return text


def generate_command_line():
    lines = zig_multiline(ROOT / 'src/main.zig', 'const usage =')
    paragraphs, current = [], []
    for line in lines + ['']:
        if line:
            current.append(line)
        elif current:
            paragraphs.append(current)
            current = []
    out = [
        '---',
        'title: "Command line"',
        'description: "Command-line flags, subcommands and exit status."',
        '---',
        '',
        '<a id="command-line" className="command-anchor" />',
        '',
    ]
    option_re = re.compile(
        r'^((?:-[A-Za-z], )?--?[A-Za-z-]+(?: (?:[A-Z][A-Z0-9_-]*|[a-z]+\|[a-z]+))?)(?:\s+(.*))?$'
    )
    intro_text = ''
    for paragraph in paragraphs:
        if paragraph[0].strip().startswith('Opens an interactive session'):
            intro_text = format_prose_paragraph(paragraph)
            break

    for paragraph in paragraphs:
        first = paragraph[0].strip()
        if first.startswith('usage:'):
            synopsis = first.removeprefix('usage:').strip()
            out.extend([
                '```sh',
                synopsis,
                '```',
                '',
            ])
            if intro_text:
                out.extend([intro_text, ''])
            commands, modeling_modifiers = [], []
            for raw in paragraph[1:]:
                stripped = raw.strip()
                if re.match(r'^(?:pose|pose edits|render only):', stripped):
                    label, rest = stripped.split(':', 1)
                    modeling_modifiers.append((label.strip(), rest.strip()))
                else:
                    commands.append(stripped)
            out.extend([
                '### Commands',
                '',
                '| Command | What it does |',
                '| --- | --- |',
            ])
            for raw in commands:
                cmd, note = command_note(raw)
                out.append(f'| {md_table_code(cmd)} | {md_table_text(note)} |')
            if modeling_modifiers:
                out.extend([
                    '',
                    '#### Modeling pose and render flags',
                    '',
                    '| Scope | Flags |',
                    '| --- | --- |',
                ])
                for label, flags in modeling_modifiers:
                    out.append(f'| {md_table_text(label)} | {md_table_code(flags)} |')
        elif first.startswith('Opens an interactive session'):
            continue
        elif first.startswith('-'):
            out.extend([
                '### Options',
                '',
                '| Flag | Description |',
                '| --- | --- |',
            ])
            flag, desc = None, []
            for raw in paragraph:
                stripped = raw.strip()
                if stripped.startswith('-'):
                    if flag is not None:
                        out.append(f'| {md_table_code(flag)} | {md_table_text(" ".join(desc))} |')
                    option = option_re.match(stripped)
                    assert option is not None, f'could not parse option: {stripped}'
                    flag = option.group(1)
                    trailing = (option.group(2) or '').strip()
                    desc = [trailing] if trailing else []
                else:
                    desc.append(stripped)
            if flag is not None:
                out.append(f'| {md_table_code(flag)} | {md_table_text(" ".join(desc))} |')
        elif first.startswith('Run cin providers'):
            out.extend(['### Providers and tracing', ''])
            prose = format_prose_paragraph(paragraph)
            # Split the long help block into readable, topic-aligned paragraphs without dropping words.
            sections = re.split(r'(?=(?:cin usage shows |SAIREN_TRACE=0 or trace off ))', prose)
            for idx, section in enumerate(s.strip() for s in sections if s.strip()):
                if idx > 0:
                    out.append('')
                out.append(section)
        elif first.startswith('Commands the model runs'):
            out.extend([
                '<Callout type="warn">',
                format_prose_paragraph(paragraph),
                '</Callout>',
            ])
        elif first.startswith('exit status:'):
            out.extend(['### Exit status', ''])
            body = format_prose_paragraph(paragraph).removeprefix('exit status:').strip()
            entries = [part.strip() for part in body.split(',') if part.strip()]
            parsed = [re.match(r'^(\d+)\s+(.+)$', entry) for entry in entries]
            if entries and all(parsed):
                out.extend(['| Code | Meaning |', '| --- | --- |'])
                for match in parsed:
                    out.append(f'| `{match.group(1)}` | {md_table_text(match.group(2))} |')
            else:
                out.append(format_prose_paragraph(paragraph))
        else:
            out.extend([format_prose_paragraph(paragraph)])
        out.append('')
    return '\n'.join(out).rstrip() + '\n'


def zig_string(text):
    return json.loads('"' + text + '"')


def commands_from_source():
    text = (ROOT / 'src/ui/interactive.zig').read_text()
    start = text.index('const commands = [_]struct')
    end = text.index('\n};', start)
    table = text[start:end]
    pattern = re.compile(r'\.\{ \.action = \.(@?"[a-z]+"|[a-z]+), \.description = "((?:\\.|[^"\\])*)"(?: \+\+ Typing\.range)? \}')
    commands = []
    for match in pattern.finditer(table):
        name = match.group(1).removeprefix('@"').removesuffix('"')
        description = zig_string(match.group(2))
        if 'Reply speed: ' in description:
            typing = (ROOT / 'src/ui/typing.zig').read_text()
            speed = re.search(r'pub const range = "([^"]+)"', typing)
            assert speed is not None, 'could not read the reply-speed range'
            description += speed.group(1)
        commands.append({'name': name, 'description': description})
    assert len(commands) == table.count('.action = .'), 'could not read every slash command'
    return commands


def command_targets(commands):
    pages = {path.stem: path.read_text() for path in OUT.glob('*.mdx')}
    missing = []
    for command in commands:
        name = command['name']
        own = re.search(rf'<a id="{re.escape(name)}"', pages.get('slash-commands', ''))
        if own:
            command['href'] = f'#{name}'
            continue
        found = False
        for page, text in pages.items():
            match = re.search(rf'`/{re.escape(name)}(?:\s|[^a-z0-9_-])', text)
            if match:
                anchor = name if re.search(rf'<a id="{re.escape(name)}"', text) else ''
                command['href'] = f'/{page}/#{anchor}' if anchor else f'/{page}/'
                found = True
                break
        if not found: missing.append('/' + name)
    if missing:
        raise ValueError('slash commands missing from documentation: ' + ', '.join(missing))


def generate_commands():
    commands = commands_from_source()
    command_targets(commands)
    return '// Generated by scripts/generate-references.py.\nexport const commands = ' + json.dumps(commands, indent=2, ensure_ascii=False) + ' as const;\n'


def emit(path, content, check, stale):
    if check:
        if not path.exists() or path.read_text() != content:
            stale.append(str(path.relative_to(ROOT)))
    else:
        path.parent.mkdir(parents=True, exist_ok=True)
        if not path.exists() or path.read_text() != content:
            path.write_text(content)
            print(f'generated {path.relative_to(ROOT)}')


def validate_links():
    legacy = []
    for path in OUT.glob('*.mdx'):
        for number, line in enumerate(path.read_text().splitlines(), 1):
            if re.search(r'\]\((?![a-z]+://)[^)]*\.md(?:#|\))', line):
                legacy.append(f'{path.name}:{number}')
    if legacy:
        raise ValueError('legacy Markdown links remain at ' + ', '.join(legacy))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--check', action='store_true', help='fail instead of rewriting stale generated files')
    args = parser.parse_args()
    stale = []
    try:
        validate_links()
        emit(OUT / 'index.mdx', generate_home(), args.check, stale)
        emit(OUT / 'command-line.mdx', generate_command_line(), args.check, stale)
        emit(DOCS / 'lib/generated-commands.ts', generate_commands(), args.check, stale)
    except (AssertionError, ValueError) as error:
        print(f'docs generation failed: {error}', file=sys.stderr)
        return 1
    if stale:
        print('stale generated docs: ' + ', '.join(stale), file=sys.stderr)
        return 1
    if args.check: print('generated docs are current; every slash command is documented')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
