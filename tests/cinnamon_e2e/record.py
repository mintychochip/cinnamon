"""Record a real checkout to an HD MP4. Requires ffmpeg with libx264."""
import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, contextmanager
import json
from pathlib import Path
import subprocess
import time

import websocket

from .demo import Browser, drive, site, storefront, trial


@contextmanager
def screencast(browser, page, frames):
    # A second connection keeps acknowledging new frames during typing pauses.
    target = page.send('Target.getTargetInfo')['targetInfo']['targetId']
    with closing(websocket.create_connection(browser.url, timeout=10, suppress_origin=True,
                                             http_no_proxy=['127.0.0.1'])) as ws:
        ws.send(json.dumps({'id': 1, 'method': 'Target.attachToTarget',
                            'params': {'targetId': target, 'flatten': True}}))
        while (reply := json.loads(ws.recv())).get('id') != 1:
            pass
        session = reply['result']['sessionId']

        def send(number, method, **params):
            ws.send(json.dumps({'id': number, 'sessionId': session, 'method': method, 'params': params}))

        def capture():
            while True:
                msg = json.loads(ws.recv())
                if 'error' in msg:
                    raise RuntimeError(msg['error'])
                if msg.get('id') == 3:
                    return
                if msg.get('method') == 'Page.screencastFrame':
                    data = msg['params']
                    send(4 + len(frames), 'Page.screencastFrameAck', sessionId=data['sessionId'])
                    frames.append((data['metadata']['timestamp'], base64.b64decode(data['data'])))

        with ThreadPoolExecutor(1) as pool:
            send(2, 'Page.startScreencast', format='jpeg', quality=97, everyNthFrame=1)
            pending = pool.submit(capture)
            try:
                yield
            finally:
                send(3, 'Page.stopScreencast')
                pending.result()


def encode(frames, path):
    # Chromium reports changed frames only. Preserve elapsed time by holding
    # each image until the next presentation timestamp, including pauses.
    fps = 30
    args = ['ffmpeg', '-loglevel', 'error', '-y', '-f', 'image2pipe', '-framerate', str(fps),
            '-vcodec', 'mjpeg', '-i', '-', '-c:v', 'libx264', '-crf', '15', '-pix_fmt', 'yuv420p',
            '-movflags', '+faststart', str(path)]
    with subprocess.Popen(args, stdin=subprocess.PIPE) as process:
        written = 0
        for i, (ts, image) in enumerate(frames):
            end = frames[i+1][0] if i+1 < len(frames) else ts + 2.5
            while written < round((end - frames[0][0]) * fps):
                process.stdin.write(image)
                written += 1
    if process.returncode:
        raise subprocess.CalledProcessError(process.returncode, args)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path)
    path = parser.parse_args().output
    frames = []
    with site() as port, Browser(paced=True) as browser, browser.page() as page:
        page.send('Emulation.setDeviceMetricsOverride', {
            'width': 1920, 'height': 1080, 'deviceScaleFactor': 1, 'mobile': False,
        })

        def record(page, steps):
            storefront(page)
            # Screencast uses viewport dimensions, not screenshot device scale.
            # Lay out at 150% inside a native 1080p viewport for legible text.
            page.evaluate("document.body.style.zoom = 1.5")
            page.evaluate('''window.audit = [];
                for (const t of ['click','input','keydown','mousemove'])
                  addEventListener(t, e => audit.push([t,e.isTrusted]), true); void 0''')
            with screencast(browser, page, frames):
                drive(page, steps)
                time.sleep(.6)
            events = page.evaluate('audit')
            counts = {t: sum(e == t for e, _ in events) for t in ("click", "input", "keydown", "mousemove")}
            chars = sum(len(step.value) for step in steps if step.action == "fill")
            if counts["click"] != 4 or counts["input"] != chars or counts["keydown"] != chars or not counts["mousemove"]:
                raise RuntimeError(f"Unexpected input sequence: {counts}")
            if not all(trusted for _, trusted in events) or not frames:
                raise RuntimeError('Missing recording or untrusted interaction')
            print('Trusted input:', counts)

        trial(page, port, 'shop', 'record', record)
    print(f'Checkout verified. Encoding {len(frames)} browser frames into {path}')
    path.parent.mkdir(parents=True, exist_ok=True)
    encode(frames, path)


if __name__ == '__main__':
    main()
