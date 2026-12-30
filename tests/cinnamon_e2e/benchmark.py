"""Run from repository root: PYTHONPATH=tests python3 -m cinnamon_e2e.benchmark"""
import argparse
import json
import shutil
import statistics

from playwright.sync_api import sync_playwright
from . import register, run
from .suite import Browser, CASES, execute, site, trial

ARMS = ('playwright', 'ranked', 'trusted', 'batch', 'exact')


def baseline(page, task):
    def button(name, root=page):
        return root.get_by_role('button', name=name, exact=True)
    if task == 'invoices':
        button('Delete', page.locator('tr', has_text='Acme Corporation')).click()
        button('Confirm deletion').click()
    elif task == 'shop':
        button('Add to cart', page.locator('article', has_text='Aurora Trail Backpack 65L')).click()
        page.get_by_label('Email', exact=True).fill('a@example.com')
        page.get_by_label('Full name', exact=True).fill('Ada Example')
        button('Place order').click()
    else:
        page.get_by_label('Email me a weekly summary').check()
        page.get_by_label('Digest day').select_option('Friday')
        button('Save notifications').click()


def measure(pw, port, rounds, *, paced=False):
    register(pw)
    samples = []
    # Same Chromium executable, viewport and workflows. Separate processes so
    # Playwright never attaches to or instruments the standalone CDP context.
    with Browser(paced=paced) as chrome, chrome.page() as direct:
        browser = pw.chromium.launch(executable_path=shutil.which(chrome.executable),
                                     args=list(chrome.flags))
        direct.send('Emulation.setDeviceMetricsOverride', {
            'width': 1280, 'height': 720, 'deviceScaleFactor': 1, 'mobile': False,
        })
        page = browser.new_page(viewport={'width': 1280, 'height': 720})
        page.set_default_timeout(2000)
        for i in range(-1, rounds):
            row = {}
            # Rotate positions and reverse direction each cycle.
            order = ARMS if (i // len(ARMS)) % 2 == 0 else ARMS[::-1]
            offset = i % len(order)
            for task in CASES:
                drivers = {
                    'playwright': lambda p, steps: baseline(p, task),
                    'ranked': run,
                    'trusted': execute,
                    'batch': lambda p, steps: run(p, steps, batch=True),
                    'exact': lambda p, steps: run(p, steps, batch=True, exact=True),
                }
                row[task] = {arm: trial(direct if arm == 'trusted' else page, port, task,
                                        f'{task}-{arm}-{i}', drivers[arm])
                             for arm in order[offset:] + order[:offset]}
            if i >= 0:
                samples.append(row)
        browser.close()
    return samples


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--rounds', type=int, default=10)
    parser.add_argument('--json', action='store_true', help='emit raw measured rounds')
    parser.add_argument('--min-speedup', type=float, default=0, help='required Playwright/trusted median ratio')
    parser.add_argument("--paced", action="store_true", help="use display-paced frames for every arm")
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error('rounds must be positive')
    with site() as port, sync_playwright() as pw:
        samples = measure(pw, port, args.rounds, paced=args.paced)
    suites = {arm: statistics.median(sum(row[t][arm] for t in CASES) for row in samples)
              for arm in ARMS}
    if args.json:
        print(json.dumps(samples))
    else:
        mode = 'paced' if args.paced else 'accelerated'
        print(f'{args.rounds} measured rounds passed ({mode}); median ms, excluding navigation')
        for arm in ARMS:
            values = {task: statistics.median(row[task][arm] for row in samples) for task in CASES}
            values['suite'] = suites[arm]
            print(arm, *(f'{k}={v:.2f}' for k, v in values.items()))
    if suites['playwright'] / suites['trusted'] < args.min_speedup:
        raise SystemExit('Trusted execution missed the requested speedup')


if __name__ == '__main__':
    main()
