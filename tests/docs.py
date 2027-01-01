"""Smoke-test `zig build docs` locally with Python Playwright and Chrome."""
from pathlib import Path
import sys
from urllib.parse import urlsplit

# Playwright imports stdlib secrets, not the adjacent secrets.py test.
if sys.path and Path(sys.path[0]).resolve() == Path(__file__).resolve().parent:
    sys.path.pop(0)
from playwright.sync_api import sync_playwright


ROOT = Path(__file__).resolve().parents[1] / 'zig-out' / 'docs'


def check_site(tab):
    tab.goto((ROOT / 'index.html').as_uri())
    pages = tab.locator('.side a').evaluate_all('links => links.map(a => a.getAttribute("href"))')
    assert pages and len(pages) == len(set(pages))
    ids = {}
    links = []
    for i, page in enumerate(pages):
        tab.goto((ROOT / page).as_uri())
        tab.evaluate('''Promise.all([...document.images].map(img => {
            img.loading = 'eager'; return img.decode();
        }))''')
        anchors = tab.locator('[id]').evaluate_all('nodes => nodes.map(n => n.id)')
        ids[page] = set(anchors)
        assert len(anchors) == len(ids[page]), page
        for rel, j in [('prev', i - 1), ('next', i + 1)]:
            link = tab.locator(f'.turn a[rel={rel}]')
            if 0 <= j < len(pages):
                assert link.get_attribute('href') == pages[j], (page, rel)
            else:
                assert link.count() == 0, (page, rel)
        for href in tab.evaluate('[...document.links].map(a => a.getAttribute("href"))'):
            links.append((page, href))
        for width in (1366, 768, 375, 320):
            tab.set_viewport_size({'width': width, 'height': 810})
            assert tab.evaluate('document.documentElement.scrollWidth <= innerWidth'), (page, width)

    tab.goto((ROOT / 'index.html').as_uri())
    tab.click('.menu summary')
    tab.click('.menu a[href="your-first-session.html"]')
    tab.wait_for_url('**/your-first-session.html')
    tab.wait_for_selector('search input')
    tab.keyboard.press('/')
    assert tab.evaluate('document.activeElement.matches("search input")')
    box = tab.locator('search input')
    box.fill('--sandbox-network')
    tab.wait_for_selector('.results a[href="command-line.html"]')
    index = tab.evaluate('window.cinnamonIndex')
    links.extend(('index.js', entry[2]) for entry in index)
    for source, href in links:
        url = urlsplit(href)
        if not url.scheme:
            target = ids[url.path or source]
            assert not url.fragment or url.fragment in target, (source, href)

    box.fill('/modeling tree')
    tab.wait_for_selector('.results a.on[href$="#modeling-tree"]')
    for name in ('review', 'reload', 'undo'):
        box.fill('/' + name)
        tab.wait_for_selector(f'.results a.on[href="slash-commands.html#{name}"]')
    box.fill('')
    box.press('Enter')
    assert tab.locator('.results a.on').count() == 0
    assert tab.url.endswith('/your-first-session.html')
    box.fill('/undo')
    tab.wait_for_selector('.results a.on')
    box.press('Enter')
    tab.wait_for_url('**/slash-commands.html#undo')
    print(f'{len(pages)} pages, {len(index)} search entries: OK')


if __name__ == '__main__':
    with sync_playwright() as playwright:
        browser = playwright.chromium.launch(channel='chrome')
        tab = browser.new_page()
        tab.set_default_timeout(5000)
        errors = []
        tab.on('pageerror', lambda error: errors.append(error))
        check_site(tab)
        assert not errors, errors
        browser.close()
