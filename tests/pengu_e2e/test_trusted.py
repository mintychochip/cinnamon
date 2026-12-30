import json
import tempfile
import unittest
from pathlib import Path
from urllib.parse import quote

from . import Step
from .transport import Browser
from .trusted import execute


class Trusted(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.browser = Browser().__enter__()
        cls.addClassCleanup(cls.browser.close)

    def setUp(self):
        self.page = self.enterContext(self.browser.page())

    def load(self, html):
        self.page.goto('data:text/html,' + quote('''<script>
          window.log = [];
          for (const type of ['click','input']) addEventListener(type,
            e => log.push([e.target.id, e.type, e.isTrusted]), true);
        </script>''' + html))

    def test_native_events_and_idempotence(self):
        self.load('''<label>Address<input id=a value=old></label>
          <label>Contact method<select id=b><option>Call<option>Mail</select></label>
          <input type=checkbox id=c aria-label="Opt in">
          <div style="height:5000px"></div><button id=d>Subscribe</button>''')
        check = Step('check', 'Opt in')
        execute(self.page, [Step('fill', 'Address', value='home'),
                            Step('select', 'Contact method', value='Mail'),
                            check, check, Step('click', 'Subscribe')])
        self.assertEqual(self.page.evaluate('log'), [
            ['a', 'input', True], ['b', 'input', True], ['c', 'click', True],
            ['c', 'input', True], ['d', 'click', True]])
        self.assertEqual(self.page.evaluate('[a.value,b.value,c.checked]'), ['home', 'Mail', True])

    def test_visible_pointer_and_typing(self):
        from .demo import Presentation
        self.load("""<label>Name<input id=n></label><button id=save>Save</button>
          <script>window.moves=0;onmousemove=e=>moves+=Number(e.isTrusted);
          window.keys=[];onkeydown=e=>keys.push([e.key,e.isTrusted]);</script>""")
        execute(self.page, [Step("fill", "Name", value="Ada"), Step("click", "Save")],
                presentation=Presentation(self.page))
        self.assertGreater(self.page.evaluate("moves"), 10)
        self.assertEqual(self.page.evaluate("keys"), [[key, True] for key in "Ada"])
        self.assertEqual(self.page.evaluate("log"), [["n", "click", True]] +
                         [["n", "input", True]] * 3 + [["save", "click", True]])

    def test_verification_stops_next_input(self):
        self.load("""<input aria-label="Company" oninput="this.value=''">
          <button id=save>Save</button>""")
        with self.assertRaisesRegex(RuntimeError, "Action did not stick"):
            execute(self.page, [Step("fill", "Company", value="Ada"), Step("click", "Save")])
        self.assertNotIn("Input.dispatchMouseEvent", self.page.trace)

    def test_animation_delay_and_reduced_round_trips(self):
        self.load("""<div id=box><button id=save>Save</button></div>
          <script>box.animate([{transform:"translateX(0)"}, {transform:"translateX(30px)"}],
            {delay: 300, duration: 500});</script>""")
        with self.assertRaisesRegex(RuntimeError, "Blocked"):
            execute(self.page, [Step("click", "Save")], timeout=90)
        self.assertEqual(self.page.evaluate("log"), [])
        self.page.evaluate("document.getAnimations().forEach(a=>a.cancel())")
        start = len(self.page.trace)
        execute(self.page, [Step("click", "Save"), Step("click", "Save")])
        trace = self.page.trace[start:]
        self.assertNotIn("Page.getFrameTree", trace)
        self.assertEqual(trace.count("Runtime.evaluate"), 3)
        self.assertEqual(trace.count("Input.dispatchMouseEvent"), 4)

    def test_cache_and_replacement(self):
        self.load('''<article>Oslo<button id=a>Reserve</button></article>
            <article>Rome<button id=b>Reserve</button></article>''')
        step = Step('click', 'Reserve', 'Oslo')
        stats = execute(self.page, [step, step])
        self.assertEqual(stats['builds'], 1)
        self.assertGreater(stats['cached'], 0)
        self.page.evaluate('''a.parentNode.remove(); b.parentNode.firstChild.data='Oslo';
                             b.disabled=true; setTimeout(()=>b.disabled=false, 70)''')
        execute(self.page, [step])
        self.assertEqual(self.page.evaluate('log.map(e=>e[0])'), ['a', 'a', 'b'])

    def test_ambiguous_and_missing(self):
        self.load('<button>Renew</button><button>Renew</button>')
        for label, reason in [('Renew', 'Ambiguous'), ('Renew subscription', 'Unavailable')]:
            with self.assertRaisesRegex(RuntimeError, reason):
                execute(self.page, [Step('click', label)], timeout=80)
        self.assertEqual(self.page.evaluate('log'), [])

    def test_lost_click_is_not_replayed(self):
        self.load("<button onmousedown=\"this.remove()\">Renew</button>")
        with self.assertRaisesRegex(RuntimeError, "Trusted click not received"):
            execute(self.page, [Step("click", "Renew")])
        self.assertEqual(self.page.trace.count("Input.dispatchMouseEvent"), 2)

    def test_overlay_and_diagnostics(self):
        self.load('<button>Renew</button><div style="position:fixed;inset:0"></div>')
        with tempfile.TemporaryDirectory() as folder:
            with self.assertRaisesRegex(RuntimeError, 'Blocked'):
                execute(self.page, [Step('click', 'Renew')], timeout=120, diagnostics=folder)
            self.assertIn('Runtime.evaluate', json.loads(Path(folder, 'trace.json').read_text()))
            self.assertGreater(Path(folder, 'failure.png').stat().st_size, 0)
        self.assertEqual(self.page.evaluate('log'), [])

    def test_late_and_moving(self):
        self.load('''<button id=start onclick="setTimeout(()=>next.hidden=false, 70)">Start</button>
          <button id=next hidden>Continue</button>''')
        execute(self.page, [Step('click', 'Start'), Step('click', 'Continue')])
        self.page.evaluate('''(function move() {
          next.style.transform=`translateX(${performance.now()}px)`;requestAnimationFrame(move)
        })()''')
        with self.assertRaisesRegex(RuntimeError, 'Blocked'):
            execute(self.page, [Step('click', 'Continue')], timeout=120)
        self.assertEqual(self.page.evaluate('log.map(e=>e[0])'), ['start', 'next'])
