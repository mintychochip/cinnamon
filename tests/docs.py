"""Smoke-test the exported Fumadocs site with Playwright and Chrome."""
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import sys
from threading import Thread
from urllib.parse import urlsplit

# Playwright imports stdlib secrets, not the adjacent secrets.py test.
if sys.path and Path(sys.path[0]).resolve() == Path(__file__).resolve().parent:
    sys.path.pop(0)
from playwright.sync_api import sync_playwright


ROOT = Path(__file__).resolve().parents[1]
SITE = ROOT / 'zig-out' / 'docs'


class QuietHandler(SimpleHTTPRequestHandler):
    def log_message(self, format, *args):
        pass


def page_routes():
    meta = json.loads((ROOT / 'docs/content/docs/meta.json').read_text())
    names = [entry for entry in meta['pages'] if not entry.startswith('---')]
    return ['/' if name == 'index' else f'/{name}/' for name in names]


def check_site(tab, base):
    routes = page_routes()
    ids = {}
    links = []
    for route in routes:
        response = tab.goto(base + route)
        assert response and response.ok, route
        tab.evaluate('''Promise.all([...document.images].map(img => {
            img.loading = 'eager'; return img.decode();
        }))''')
        anchors = tab.locator('[id]').evaluate_all('nodes => nodes.map(n => n.id)')
        ids[route] = set(anchors)
        assert len(anchors) == len(ids[route]), route
        for href in tab.evaluate('[...document.links].map(a => a.getAttribute("href"))'):
            links.append((route, href))
        for width in (1366, 768, 375, 320):
            tab.set_viewport_size({'width': width, 'height': 810})
            tab.wait_for_function('document.documentElement.scrollWidth <= innerWidth')
        tab.set_viewport_size({'width': 1366, 'height': 810})

    for source, href in links:
        url = urlsplit(href)
        if url.scheme or url.netloc or not url.fragment:
            continue
        route = url.path or source
        if not route.endswith('/'):
            route += '/'
        if route in ids:
            assert url.fragment in ids[route], (source, href)

    tab.goto(base + '/your-first-session/')
    tab.locator('a[href="#reproduce-the-bug"]').first.click()
    tab.wait_for_url('**/your-first-session/#reproduce-the-bug')

    # Mock the clipboard so a local browser test never replaces the user's text.
    tab.evaluate('''Object.defineProperty(navigator, 'clipboard', {value: {
        writeText(text) { window.copied = text; }
    }})''')
    snippet = tab.locator('pre').filter(has_text='cat > shipping.py')
    figure = snippet.locator('xpath=ancestor::figure[1]')
    figure.get_by_role('button', name='Copy Text').press('Enter')
    assert tab.evaluate('window.copied') == snippet.text_content()

    tab.locator('[data-search-full]').click()
    dialog = tab.get_by_role('dialog')
    box = dialog.locator('input[placeholder="Search"]')
    box.fill('--sandbox-network')
    dialog.get_by_text('--sandbox-network on|off', exact=False).first.wait_for()
    box.fill('/undo')
    hit = dialog.get_by_text('Applying is undone with /undo like a turn', exact=False).first
    hit.wait_for()
    hit.click()
    tab.wait_for_url('**/slash-commands/**')
    tab.locator('.command-catalog summary').click()
    tab.locator('.command-catalog a[href="#review"]').click()
    tab.wait_for_url('**/slash-commands/#review')
    assert tab.locator('#review').count() == 1
    assert tab.get_by_text('lists the layers subagents left', exact=False).first.is_visible()

    response = tab.request.get(base + '/api/search')
    assert response.ok and len(response.body()) > 1000
    response = tab.request.get(base + '/llms.mdx/architecture.md')
    assert response.ok and b'# Architecture' in response.body()
    print(f'{len(routes)} pages, {len(links)} links, static search and Markdown endpoints: OK')


if __name__ == '__main__':
    server = ThreadingHTTPServer(('127.0.0.1', 0), partial(QuietHandler, directory=SITE))
    Thread(target=server.serve_forever, daemon=True).start()
    base = f'http://127.0.0.1:{server.server_port}'
    try:
        with sync_playwright() as playwright:
            browser = playwright.chromium.launch(channel='chrome')
            tab = browser.new_page()
            tab.set_default_timeout(8000)
            errors = []
            tab.on('pageerror', lambda error: errors.append(error))
            check_site(tab, base)
            assert not errors, errors
            browser.close()
    finally:
        server.shutdown()
