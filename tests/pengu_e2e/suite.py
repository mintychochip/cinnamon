"""Local HTTP workflows shared by the standalone check and the A/B runner."""
import json
import sys
import threading
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from http.server import ThreadingHTTPServer
from time import perf_counter

from . import ROOT, Step
from .transport import Browser
from .trusted import execute

sys.path.insert(0, str(ROOT / 'bench'))
from browser_ab import EVENTS, LOCK, Site, TASKS

CASES = {
    'invoices': ([Step('click', 'Delete', 'Acme Corporation'), Step('click', 'Confirm deletion')],
                 'Invoice 42 was deleted.'),
    'shop': ([Step('click', 'Add to cart', 'Aurora Trail Backpack 65L'),
              Step('fill', 'Email', value='a@example.com'),
              Step('fill', 'Full name', value='Ada Example'), Step('click', 'Place order')],
             'Order placed for a@example.com.'),
    'settings': ([Step('check', 'Email me a weekly summary'),
                  Step('select', 'Digest day', value='Friday'), Step('click', 'Save notifications')],
                 'Notifications saved.'),
}


@contextmanager
def site():
    with ThreadingHTTPServer(('127.0.0.1', 0), Site) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            yield server.server_port
        finally:
            server.shutdown()


# Identical wait semantics for both drivers; wait for the app, not a sleep.
ORACLE = '''new Promise((resolve, reject) => {
  const observer = new MutationObserver(check);
  const timer = setTimeout(() => {observer.disconnect(); reject(Error('Wrong UI state'))}, 2000);
  function check() {
    const status = document.querySelector('[role=status]');
    if (status?.innerText !== EXPECTED || !status.checkVisibility()) return;
    if (document.title === 'Shop' && document.querySelector('#who')?.value !== 'Ada Example') return;
    observer.disconnect(); clearTimeout(timer); resolve(true);
  }
  observer.observe(document, {subtree:true, childList:true, characterData:true, attributes:true});
  check();
})'''


def trial(page, port, task, key, driver):
    steps, status = CASES[task]
    page.goto(f'http://127.0.0.1:{port}/{task}?run={key}')
    start = perf_counter()
    driver(page, steps)
    page.evaluate(ORACLE.replace('EXPECTED', json.dumps(status)))
    elapsed = (perf_counter() - start) * 1000
    with LOCK:
        events = EVENTS.pop(key, [])
    if not TASKS[task]['right'](events):
        raise AssertionError(f'{key}: unexpected events {events}')
    return elapsed


def main():
    with site() as port, Browser() as browser:
        def check(task):
            with browser.page() as page:
                trial(page, port, task, task, execute)
                posts = [e['params']['response'] for e in page.events
                         if e['method'] == 'Network.responseReceived'
                         and '/event?' in e['params']['response']['url']]
                if len(posts) != (2 if task == 'shop' else 1) or any(r['status'] != 200 for r in posts):
                    raise AssertionError(f'Unexpected network responses: {task}')
                return task

        with ThreadPoolExecutor(len(CASES)) as pool:
            for task in pool.map(check, CASES):
                print('ok', task)


if __name__ == '__main__':
    main()
