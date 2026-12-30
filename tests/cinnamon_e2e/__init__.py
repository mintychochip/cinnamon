"""Internal Chromium E2E runner for native, single-document controls."""
import json
from dataclasses import asdict, dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TREE = (ROOT / 'src/browser/extension/tree.js').read_text()
ENGINE = Path(__file__).with_name('engine.js').read_text()
MODEL = Path(__file__).with_name('model.js').read_text()
SOURCE = '(() => {\n' + TREE + '\n' + MODEL + '\n' + ENGINE + '\n})()'


@dataclass(frozen=True)
class Step:
    action: str
    name: str
    context: str = ''
    value: str = ''

    def __post_init__(self):
        if self.action not in ('click', 'fill', 'check', 'select') or not self.name.strip():
            raise ValueError('Expected a supported action and nonempty control name')


def register(playwright):
    """Call once before creating pages."""
    playwright.selectors.register('cinnamon', script=SOURCE, content_script=True)


def run(page, steps, *, batch=False, exact=False, timeout=2000):
    """Default: Playwright actionability. Batch: synthetic events for local fixtures only."""
    if batch:
        return page.evaluate('args => ' + SOURCE + '.batch(args)',
                             [[asdict(step) for step in steps], timeout, exact])
    for step in steps:
        query = asdict(step)
        del query['value']
        locator = page.locator('cinnamon=' + json.dumps(query))
        if step.action == 'select':
            locator.select_option(value=step.value, timeout=timeout)
        elif step.action == 'fill':
            locator.fill(step.value, timeout=timeout)
        elif step.action == 'check':
            locator.check(timeout=timeout)
        else:
            locator.click(timeout=timeout)
