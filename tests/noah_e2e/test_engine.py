import unittest
from playwright.sync_api import Error, sync_playwright
from . import Step, register, run


class Decisions(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.pw = sync_playwright().start()
        cls.addClassCleanup(cls.pw.stop)
        register(cls.pw)
        cls.browser = cls.pw.chromium.launch()
        cls.addClassCleanup(cls.browser.close)

    def setUp(self):
        self.page = self.browser.new_page()
        self.addCleanup(self.page.close)
        self.page.set_content('''<article>Invoice 420<button>Delete</button></article>
            <article>Invoice 42<button>Delete</button></article>
            <script>window.events=[];document.onclick=e=>events.push([e.target.parentNode.innerText,e.isTrusted])</script>''')

    def test_context_and_input_fidelity(self):
        for batch in (False, True):
            run(self.page, [Step('click', 'Delete', 'Invoice 42')], batch=batch)
        self.assertEqual(self.page.evaluate('events.map(([s,t])=>[s.startsWith("Invoice 42Delete"),t])'),
                         [[True, True], [True, False]])

    def test_ambiguous(self):
        for batch in (False, True):
            with self.assertRaisesRegex(Error, 'Ambiguous'):
                run(self.page, [Step('click', 'Delete')], batch=batch)
        self.assertEqual(self.page.evaluate('events'), [])

    def test_tied_ranking(self):
        self.page.set_content("<article>Blue Red<button>Buy</button></article>"
                              "<article>Red Blue<button>Buy</button></article>")
        with self.assertRaisesRegex(Error, "Uncertain ranking"):
            run(self.page, [Step("click", "Buy", "Blue Red")], batch=True)

    def test_unavailable(self):
        self.page.evaluate('document.querySelectorAll("button")[1].disabled=true')
        for context in ('Invoice 42', 'Invoice 4'):
            with self.assertRaisesRegex(Error, 'Unavailable'):
                run(self.page, [Step('click', 'Delete', context)], batch=True, timeout=50)
        self.assertEqual(self.page.evaluate('events'), [])
