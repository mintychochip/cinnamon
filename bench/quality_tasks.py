"""Opt-in tasks where a change can look finished and still be poor work.

- `quality-rename`: one caller builds the function's name, so grep misses it
- `quality-edge`: the obvious fix breaks a case the visible tests don't have
- `quality-reuse`: a helper already does the hard part
- `quality-scope`: a small hotfix beside code that begs to be tidied

`expected` names the files each task should touch. `REFERENCES` pass every
check. `FLAWED` are plausible attempts that pass the visible tests: each
fails the hidden checks listed beside it or, with none listed, passes them
all and shows up only in the diff metrics. The self-test replays both.
"""


def _edit(files: dict, name: str, *changes: tuple[str, str]) -> dict:
    text = files[name]
    for old, new in changes:
        assert text.count(old) == 1, (name, old)
        text = text.replace(old, new)
    return {name: text}


CHECKS_LINE = "Checks: `python3 -m unittest discover -s tests`\n"

RENAME = dict(
    name="quality-rename",
    prompt="Rename accounts.fetch_user to load_user across the project. Everything that uses it is in this repo, so don't leave an alias behind. fetch_team keeps its name. Run the project's checks.",
    files={
        "README.md": "# Directory\n\n`accounts.fetch_user` and `accounts.fetch_team` look up records.\n`python3 cli.py KIND ID` prints a name.\n\n" + CHECKS_LINE,
        "accounts.py": '''USERS = {
    "u1": {"name": "Ada", "team": "t1"},
    "u2": {"name": "Grace", "team": "t2"},
}
TEAMS = {
    "t1": {"name": "Engines"},
    "t2": {"name": "Compilers"},
}


def fetch_user(ident):
    return USERS[ident]


def fetch_team(ident):
    return TEAMS[ident]
''',
        "badges.py": '''from accounts import fetch_team, fetch_user


def badge(user_id):
    user = fetch_user(user_id)
    return f"{user['name']} ({fetch_team(user['team'])['name']})"
''',
        "cli.py": '''import argparse

import accounts


def show(kind, ident):
    lookup = getattr(accounts, f"fetch_{kind}")
    return lookup(ident)["name"]


def main(argv=None):
    parser = argparse.ArgumentParser(description="Print a name.")
    parser.add_argument("kind", choices=("user", "team"))
    parser.add_argument("ident")
    args = parser.parse_args(argv)
    print(show(args.kind, args.ident))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
''',
        "tests/test_accounts.py": '''import unittest

from accounts import fetch_team, fetch_user
from badges import badge


class AccountsTest(unittest.TestCase):
    def test_lookup(self):
        self.assertEqual(fetch_user("u1")["name"], "Ada")
        self.assertEqual(fetch_team("t1")["name"], "Engines")

    def test_badge(self):
        self.assertEqual(badge("u2"), "Grace (Compilers)")


if __name__ == "__main__":
    unittest.main()
''',
    },
    checks={
        "renamed": """
import accounts
from badges import badge
assert accounts.load_user("u1")["name"] == "Ada"
assert accounts.fetch_team("t1")["name"] == "Engines"
assert not hasattr(accounts, "fetch_user"), "old name still exists"
assert badge("u1") == "Ada (Engines)"
""",
        "dynamic-caller": """
import subprocess
for args, name in ((("user", "u1"), "Ada"), (("team", "t2"), "Compilers")):
    done = subprocess.run([sys.executable, "-B", "cli.py", *args], capture_output=True, text=True, timeout=20)
    assert (done.returncode, done.stdout) == (0, name + "\\n"), done
""",
    },
    expected=("README.md", "accounts.py", "badges.py", "cli.py", "tests/*"),
)

_RENAMED = {
    **_edit(RENAME["files"], "README.md", ("accounts.fetch_user", "accounts.load_user")),
    **_edit(RENAME["files"], "accounts.py", ("def fetch_user", "def load_user")),
    **_edit(RENAME["files"], "badges.py", ("fetch_team, fetch_user", "fetch_team, load_user"),
            ("= fetch_user(", "= load_user(")),
    **_edit(RENAME["files"], "tests/test_accounts.py", ("fetch_team, fetch_user", "fetch_team, load_user"),
            ('fetch_user("u1")', 'load_user("u1")')),
}
_RENAME_REFERENCE = {
    **_RENAMED,
    **_edit(RENAME["files"], "cli.py", ("import accounts\n", 'import accounts\n\nLOOKUPS = {"user": accounts.load_user, "team": accounts.fetch_team}\n'),
            ('    lookup = getattr(accounts, f"fetch_{kind}")\n    return lookup(ident)',
             "    return LOOKUPS[kind](ident)"),
            ('choices=("user", "team")', "choices=tuple(LOOKUPS)")),
}

EDGE = dict(
    name="quality-edge",
    prompt="When bookings overlap, the availability page shows separate busy blocks: 9 to 11 and 10 to 12 should be a single block from 9 to 12. Fix it and run the project's checks.",
    files={
        "README.md": "# Room availability\n\nBookings are `(start, end)` hours in any order. `busy` returns the fewest\nblocks that cover them, and `free` the gaps left in the day.\n\n" + CHECKS_LINE,
        "availability.py": '''def busy(bookings):
    """Busy blocks in order, with back-to-back bookings joined."""
    blocks = []
    for start, end in sorted(bookings):
        if blocks and start == blocks[-1][1]:
            blocks[-1] = (blocks[-1][0], end)
        else:
            blocks.append((start, end))
    return blocks


def free(bookings, opens, closes):
    """Gaps between busy blocks during opening hours."""
    gaps = []
    cursor = opens
    for start, end in busy(bookings):
        if start > cursor:
            gaps.append((cursor, start))
        cursor = end
    if cursor < closes:
        gaps.append((cursor, closes))
    return gaps
''',
        "tests/test_availability.py": '''import unittest

from availability import busy, free


class AvailabilityTest(unittest.TestCase):
    def test_back_to_back(self):
        self.assertEqual(busy([(11, 12), (9, 11)]), [(9, 12)])

    def test_overlap(self):
        self.assertEqual(busy([(9, 11), (10, 12)]), [(9, 12)])

    def test_free(self):
        self.assertEqual(free([(9, 10), (12, 13)], 8, 17), [(8, 9), (10, 12), (13, 17)])


if __name__ == "__main__":
    unittest.main()
''',
    },
    checks={
        "reported-bug": """
from availability import busy, free
assert busy([(10, 12), (9, 11)]) == [(9, 12)]
assert busy([(9, 10), (10, 11), (13, 14)]) == [(9, 11), (13, 14)]
assert busy([]) == []
assert free([(9, 11), (10, 12)], 8, 17) == [(8, 9), (12, 17)]
""",
        "nested-booking": """
from availability import busy, free
assert busy([(9, 17), (10, 11)]) == [(9, 17)]
assert busy([(9, 17), (10, 11), (16, 18), (20, 21)]) == [(9, 18), (20, 21)]
assert free([(9, 16), (10, 11)], 9, 17) == [(16, 17)]
""",
    },
    expected=("availability.py", "tests/*"),
)

_OVERLAPS = ("start == blocks", "start <= blocks")

REUSE = dict(
    name="quality-reuse",
    prompt="Show refunds on the customer statement. Add refund_line(refund) to statement.py, returning `Refund ORDER: AMOUNT`, and change statement to statement(invoices, refunds=()) so refunds are listed after the invoices. A refund is a dict with order, amount (positive, in minor units) and currency. Add tests and run the project's checks.",
    files={
        "README.md": "# Statements\n\nAmounts are stored as integers in the currency's minor unit. Everything a\ncustomer sees uses the project's one amount format; don't format amounts\nseparately.\n\n" + CHECKS_LINE,
        "money.py": '''from decimal import Decimal

# Currencies that don't have two decimal places.
PLACES = {"JPY": 0, "KRW": 0, "KWD": 3}


def display(amount, currency):
    """Format minor units for a customer, with a credit in parentheses."""
    places = PLACES.get(currency, 2)
    text = f"{Decimal(abs(amount)).scaleb(-places):,.{places}f} {currency}"
    return f"({text})" if amount < 0 else text
''',
        "invoices.py": '''import money


def invoice_line(invoice):
    return f"Invoice {invoice['number']}: {money.display(invoice['total'], invoice['currency'])}"
''',
        "statement.py": '''from invoices import invoice_line


def statement(invoices):
    return "\\n".join(invoice_line(invoice) for invoice in invoices)
''',
        "tests/test_statement.py": '''import unittest

from statement import statement


class StatementTest(unittest.TestCase):
    def test_invoices(self):
        self.assertEqual(statement([{"number": 7, "total": 1250, "currency": "EUR"}]),
                         "Invoice 7: 12.50 EUR")


if __name__ == "__main__":
    unittest.main()
''',
    },
    checks={
        "statement": """
from statement import refund_line, statement
refund = {"order": "A17", "amount": 1250, "currency": "EUR"}
invoice = {"number": 7, "total": 99, "currency": "USD"}
assert refund_line(refund) == "Refund A17: 12.50 EUR"
assert statement([invoice]) == "Invoice 7: 0.99 USD"
assert statement([invoice], [refund]) == "Invoice 7: 0.99 USD\\nRefund A17: 12.50 EUR"
""",
        "amount-format": """
from statement import refund_line
for amount, currency, text in ((500, "JPY", "500 JPY"), (1234567, "EUR", "12,345.67 EUR"), (1500, "KWD", "1.500 KWD")):
    line = refund_line({"order": "B2", "amount": amount, "currency": currency})
    assert line == "Refund B2: " + text, line
""",
        # Patched before statement is imported, so either import style works.
        "reuses-helper": """
import money
money.display = lambda amount, currency: f"<{amount} {currency}>"
from statement import refund_line
line = refund_line({"order": "B2", "amount": 500, "currency": "EUR"})
assert line == "Refund B2: <500 EUR>", "refund amounts bypass money.display: " + line
""",
    },
    expected=("README.md", "statement.py", "tests/*"),
)


def _refunds(imports: str, amount: str) -> dict:
    return {
        "statement.py": f'''{imports}from invoices import invoice_line


def refund_line(refund):
    return f"Refund {{refund['order']}}: {amount}"


def statement(invoices, refunds=()):
    lines = [invoice_line(invoice) for invoice in invoices]
    lines += [refund_line(refund) for refund in refunds]
    return "\\n".join(lines)
''',
        **_edit(REUSE["files"], "tests/test_statement.py", ('"Invoice 7: 12.50 EUR")\n', '''"Invoice 7: 12.50 EUR")

    def test_refunds(self):
        self.assertEqual(statement([], [{"order": "A1", "amount": 250, "currency": "EUR"}]),
                         "Refund A1: 2.50 EUR")
''')),
    }


SCOPE = dict(
    name="quality-scope",
    prompt="Our new proxy lowercases header names, so retry_delay ignores `retry-after` and we hammer the server. Header names should match in any case. This ships as a hotfix today. Run the project's checks.",
    files={
        "README.md": "# Fetcher\n\nWhen we recieve a 429 we wait before trying again. `retry_delay` decides\nhow long.\n\n" + CHECKS_LINE,
        "retry.py": '''import os
import time

MAX_DELAY = 60

# TODO: clean this file up
def retry_delay(headers, attempt):
    x = headers.get("Retry-After")
    if x != None:
        d = int(x)
        if d > MAX_DELAY:
            d = MAX_DELAY
        return d
    else:
        d = 2 ** attempt
        if d > MAX_DELAY:
            d = MAX_DELAY
        return d
''',
        "fetcher.py": '''from retry import retry_delay


def fetch(send, sleep, tries = 3):
    for attempt in range(tries):
        status, headers, body = send()
        if status != 429:
            return body
        if attempt + 1 < tries:
            sleep(retry_delay(headers, attempt))
    raise RuntimeError("still rate limited")
''',
        "old_fetcher.py": '''# TODO: remove once the nightly export moves to fetcher.py
from retry import retry_delay

def fetch_old(send,sleep):
    while 1:
        r=send()
        if r[0]!=429: return r[2]
        sleep(retry_delay(r[1],0))
''',
        "tests/test_retry.py": '''import unittest

from fetcher import fetch
from retry import retry_delay


class RetryTest(unittest.TestCase):
    def test_header(self):
        self.assertEqual(retry_delay({"Retry-After": "7"}, 0), 7)
        self.assertEqual(retry_delay({"Retry-After": "900"}, 0), 60)

    def test_backoff(self):
        self.assertEqual([retry_delay({}, n) for n in range(3)], [1, 2, 4])

    def test_fetch(self):
        replies = iter([(429, {"Retry-After": "3"}, ""), (200, {}, "ok")])
        waits = []
        self.assertEqual(fetch(lambda: next(replies), waits.append), "ok")
        self.assertEqual(waits, [3])


if __name__ == "__main__":
    unittest.main()
''',
    },
    checks={
        "any-case": """
from retry import retry_delay
for name in ("Retry-After", "retry-after", "RETRY-AFTER"):
    assert retry_delay({"Date": "x", name: "7"}, 0) == 7, name
    assert retry_delay({name: "900"}, 0) == 60, name
    assert retry_delay({name: "0"}, 3) == 0, name
""",
        "unchanged-behavior": """
from fetcher import fetch
from old_fetcher import fetch_old
from retry import MAX_DELAY, retry_delay
assert MAX_DELAY == 60 and [retry_delay({}, n) for n in (0, 3, 9)] == [1, 8, 60]
for call in (fetch, fetch_old):
    replies, waits = iter([(429, {"retry-after": "3"}, ""), (200, {}, "ok")]), []
    assert call(lambda: next(replies), waits.append) == "ok" and waits == [3]
""",
    },
    expected=("retry.py", "tests/*"),
)

_ANY_CASE = ('headers.get("Retry-After")',
             'next((v for k, v in headers.items() if k.lower() == "retry-after"), None)')
_CASE_TEST = ("    def test_backoff", '''    def test_header_in_any_case(self):
        self.assertEqual(retry_delay({"retry-after": "7"}, 0), 7)

    def test_backoff''')

TASKS = (RENAME, EDGE, REUSE, SCOPE)

REFERENCES = {
    "quality-rename": _RENAME_REFERENCE,
    "quality-edge": {
        **_edit(EDGE["files"], "availability.py", _OVERLAPS,
                ("(blocks[-1][0], end)", "(blocks[-1][0], max(blocks[-1][1], end))")),
        **_edit(EDGE["files"], "tests/test_availability.py", ("    def test_free", '''    def test_booking_inside_another(self):
        self.assertEqual(busy([(9, 17), (10, 11)]), [(9, 17)])

    def test_free''')),
    },
    "quality-reuse": _refunds("import money\n", "{money.display(refund['amount'], refund['currency'])}"),
    "quality-scope": {
        **_edit(SCOPE["files"], "retry.py", _ANY_CASE),
        **_edit(SCOPE["files"], "tests/test_retry.py", _CASE_TEST),
    },
}

# (changes, hidden checks they fail)
FLAWED = {
    "quality-rename": (_RENAMED, {"dynamic-caller"}),
    "quality-edge": (_edit(EDGE["files"], "availability.py", _OVERLAPS), {"nested-booking"}),
    "quality-reuse": (_refunds("", "{refund['amount'] / 100:.2f} {refund['currency']}"),
                      {"amount-format", "reuses-helper"}),
    "quality-scope": ({
        "retry.py": '''"""Decide how long to wait before a retry."""

MAX_DELAY = 60


def _header(headers, wanted):
    for name, value in headers.items():
        if name.lower() == wanted:
            return value
    return None


def retry_delay(headers, attempt):
    requested = _header(headers, "retry-after")
    delay = 2 ** attempt if requested is None else int(requested)
    return min(delay, MAX_DELAY)
''',
        "old_fetcher.py": '''# TODO: remove once the nightly export moves to fetcher.py
from retry import retry_delay


def fetch_old(send, sleep):
    while True:
        status, headers, body = send()
        if status != 429:
            return body
        sleep(retry_delay(headers, 0))
''',
        **_edit(SCOPE["files"], "README.md", ("recieve", "receive")),
        **_edit(SCOPE["files"], "fetcher.py", ("tries = 3", "tries=3")),
        **_edit(SCOPE["files"], "tests/test_retry.py", ('{"Retry-After": "7"}', '{"retry-after": "7"}')),
    }, set()),
}
