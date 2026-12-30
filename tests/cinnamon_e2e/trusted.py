"""Independent Chromium input executor. No Playwright imports or synthetic events."""
import json
from dataclasses import asdict
from pathlib import Path

from . import SOURCE


def execute(page, steps, *, timeout=2000, diagnostics=None, presentation=None):
    """Execute in the current document. Never replay a possibly committed action."""
    try:
        frame = page.frame_id or page.send('Page.getFrameTree')['frameTree']['frame']['id']
        world = page.send('Page.createIsolatedWorld', {
            'frameId': frame, 'worldName': 'cinnamon-e2e',
        })['executionContextId']

        def evaluate(expression):
            result = page.send('Runtime.evaluate', {
                'expression': expression, 'contextId': world,
                'awaitPromise': True, 'returnByValue': True,
            })
            if 'exceptionDetails' in result:
                error = result['exceptionDetails']
                raise RuntimeError(error.get('exception', {}).get('description', error['text']))
            return result['result'].get('value')

        # Fold installation into the first resolution and verify each input
        # before resolving its successor in the same renderer call.
        prefix = 'globalThis.cinnamon ??= ' + SOURCE + ';'
        for step in steps:
            query = json.dumps(asdict(step))
            if presentation:
                preview = evaluate(prefix + f'cinnamon.target({query}, {int(timeout)}, true)')
                prefix = ''
                if preview.get('skip'):
                    continue
                presentation.move(page, preview)
                if step.action == "fill":
                    point = evaluate(f"cinnamon.target({query}, {int(timeout)}, false, true)")
                    click(page, point, presentation, preview)
                    evaluate("cinnamon.verify({action: 'click'})")
            pointer_only = presentation is not None and step.action in ('click', 'check')
            target = evaluate(prefix + f'cinnamon.target({query}, {int(timeout)}, false, {json.dumps(pointer_only)})')
            prefix = ''
            if target.get('skip'):
                continue
            if step.action == 'fill':
                if presentation and step.value:
                    presentation.type_text(page, step.value)
                elif step.value:
                    page.send('Input.insertText', {'text': step.value})
                else:
                    keypress(page, 'Backspace')
            elif step.action == 'select':
                keypress(page, target['key'])
            else:
                click(page, target, presentation, preview if presentation else None)
            prefix = f'cinnamon.verify({query});'
        return evaluate(prefix + 'cinnamon.stats')
    except Exception as failure:
        if diagnostics:
            try:
                out = Path(diagnostics)
                out.mkdir(parents=True, exist_ok=True)
                (out / "trace.json").write_text(json.dumps(page.trace, indent=2))
                page.screenshot(out / "failure.png")
            except Exception as error:
                failure.add_note(f"Could not save failure evidence: {error}")
        raise


def click(page, target, presentation, preview):
    if presentation and target != preview:
        raise RuntimeError(f"Target moved during pointer travel: {preview} to {target}")
    for event in ("mousePressed", "mouseReleased"):
        page.send("Input.dispatchMouseEvent", {
            **target, "type": event, "button": "left", "clickCount": 1,
        })
        if presentation and event == "mousePressed":
            presentation.hold()


def keypress(page, key):
    code = {'Home': 36, 'End': 35, 'ArrowDown': 40, 'ArrowUp': 38, 'Backspace': 8}[key]
    for event in ('rawKeyDown', 'keyUp'):
        page.send('Input.dispatchKeyEvent', {
            'type': event, 'key': key, 'code': key, 'windowsVirtualKeyCode': code,
        })
