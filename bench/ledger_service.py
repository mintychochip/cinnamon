"""A large-file multi-module task designed to benchmark selective reading,
bounded search, and hash-anchored line patching (~1,700 lines / ~62 KB across
7 files).

The bugs live inside three specific functions buried deep in 250-350 line
modules, surrounded by realistic neighboring code (reporting, audit trails,
serializers, validators) that should NOT need to be loaded in full.
"""

NAME = "ledger-service"

PROMPT = """\
Fix three bugs in the `ledger` package and add regression tests for each.
Keep everything dependency-free, preserve existing output shapes and passing
tests, and run `python3 -m unittest discover -s tests` when done.

1. `close_period` in `ledger/posting.py`:
   When closing a fiscal period, revenue and expense accounts must be closed
   into the specified `retained_earnings_account` (default `"3100"`). Currently,
   expense accounts with a net credit balance (e.g. a refund/rebate) or revenue
   accounts with a net debit balance are mishandled because `abs()` is applied
   before netting, and entries marked `adjusting=True` are accidentally excluded
   from the closing balance. Compute each revenue/expense account's signed net
   balance over all entries in the period (including adjusting entries), zero it
   out with a balanced closing entry posted on `period.end_date`, and post the
   net income/loss offset to `retained_earnings_account`. Do not post a closing
   entry if all revenue/expense accounts already net to zero.

2. `reconcile_statement` in `ledger/reconciliation.py`:
   Amount matching with `tolerance_cents` currently uses strict `<` instead of
   inclusive `<=`, so a bank line whose difference equals `tolerance_cents` is
   left unmatched. Also, when multiple unmatched ledger entries qualify within
   both `date_window_days` and `tolerance_cents`, pick the candidate with the
   smallest `abs(amount_diff)` first, then smallest `abs(date_diff_days)`, then
   lexicographically smallest `entry_id` (currently it picks the latest date).

3. `revalue_open_balances` in `ledger/fx.py`:
   When revaluing foreign-currency open balances from `book_rate` to `spot_rate`,
   rounding currently truncates via `int()` instead of using the module's
   `round_half_up` helper, AND unrealized gain/loss has the wrong sign for
   `"liability"` accounts: for `"asset"` accounts, an increase in spot rate is
   a positive unrealized gain (`spot_base - book_base`), whereas for
   `"liability"` accounts, an increase in spot rate is an unrealized loss
   (`book_base - spot_base`). Accounts already in `base_currency` must be
   skipped (not emitted with zero gain/loss).
"""

FILES = {
    "README.md": """\
# Ledger Service

Dependency-free double-entry accounting, bank reconciliation, FX revaluation,
financial reporting, and hash-chained audit logging. All monetary amounts are
integer cents.

Packages:
- `ledger/models.py`: accounts, journal entries, fiscal periods, serializers
- `ledger/posting.py`: posting engine, reversals, trial balance, period closing
- `ledger/reconciliation.py`: bank statement parser and matcher
- `ledger/fx.py`: FX rate table, cross rates, currency conversion, revaluation
- `ledger/reporting.py`: income statement, balance sheet, cash flow, formatters
- `ledger/audit.py`: tamper-evident hash-chained audit log

Checks:
```sh
python3 -m unittest discover -s tests
```
""",
    "ledger/__init__.py": """\
from .models import Account, FiscalPeriod, JournalEntry, PostingLine
from .posting import LedgerEngine
from .reconciliation import BankLine, reconcile_statement
from .fx import FxTable, convert_amount, revalue_open_balances

__all__ = [
    "Account",
    "FiscalPeriod",
    "JournalEntry",
    "PostingLine",
    "LedgerEngine",
    "BankLine",
    "reconcile_statement",
    "FxTable",
    "convert_amount",
    "revalue_open_balances",
]
""",
    "ledger/models.py": '''"""Core domain models, validation helpers, and serializers."""

from dataclasses import dataclass, field
from datetime import date
import csv
import io
import json

ACCOUNT_TYPES = ("asset", "liability", "equity", "revenue", "expense")
DEBIT_NORMAL = frozenset({"asset", "expense"})
CREDIT_NORMAL = frozenset({"liability", "equity", "revenue"})
VALID_CURRENCIES = frozenset({"USD", "EUR", "GBP", "JPY", "CHF", "CAD", "AUD"})


def parse_iso_date(value):
    if isinstance(value, date):
        return value
    if not isinstance(value, str) or len(value.strip()) != 10:
        raise ValueError(f"invalid ISO date: {value!r}")
    return date.fromisoformat(value.strip())


def format_cents(cents, currency="USD"):
    if isinstance(cents, bool) or not isinstance(cents, int):
        raise ValueError("cents must be an integer")
    sign = "-" if cents < 0 else ""
    whole, frac = divmod(abs(cents), 100)
    return f"{sign}{currency} {whole:,}.{frac:02d}"


def validate_currency(code):
    if not isinstance(code, str):
        raise ValueError("currency must be a string")
    norm = code.strip().upper()
    if norm not in VALID_CURRENCIES:
        raise ValueError(f"unsupported currency: {code!r}")
    return norm


def validate_cents(value, field_name="amount_cents", allow_negative=False):
    if isinstance(value, bool) or not isinstance(value, int):
        raise ValueError(f"{field_name} must be an integer")
    if not allow_negative and value < 0:
        raise ValueError(f"{field_name} cannot be negative")
    return value


@dataclass(frozen=True)
class Account:
    code: str
    name: str
    account_type: str
    currency: str = "USD"
    active: bool = True
    parent_code: str = ""
    tags: tuple = ()

    def __post_init__(self):
        if not isinstance(self.code, str) or not self.code.strip():
            raise ValueError("account code required")
        if not isinstance(self.name, str) or not self.name.strip():
            raise ValueError("account name required")
        if self.account_type not in ACCOUNT_TYPES:
            raise ValueError(f"invalid account_type: {self.account_type!r}")
        validate_currency(self.currency)

    @property
    def normal_side(self):
        return "debit" if self.account_type in DEBIT_NORMAL else "credit"

    def is_temporary(self):
        return self.account_type in ("revenue", "expense")

    def to_dict(self):
        return {
            "code": self.code,
            "name": self.name,
            "account_type": self.account_type,
            "currency": self.currency,
            "active": self.active,
            "parent_code": self.parent_code,
            "tags": list(self.tags),
        }

    @classmethod
    def from_dict(cls, data):
        return cls(
            code=data["code"],
            name=data["name"],
            account_type=data["account_type"],
            currency=data.get("currency", "USD"),
            active=bool(data.get("active", True)),
            parent_code=data.get("parent_code", ""),
            tags=tuple(data.get("tags", ())),
        )


@dataclass(frozen=True)
class PostingLine:
    account_code: str
    debit_cents: int = 0
    credit_cents: int = 0
    memo: str = ""
    department: str = ""

    def __post_init__(self):
        if not isinstance(self.account_code, str) or not self.account_code.strip():
            raise ValueError("account_code required")
        validate_cents(self.debit_cents, "debit_cents")
        validate_cents(self.credit_cents, "credit_cents")
        if self.debit_cents > 0 and self.credit_cents > 0:
            raise ValueError("a posting line cannot have both debit and credit")
        if self.debit_cents == 0 and self.credit_cents == 0:
            raise ValueError("a posting line must have a positive debit or credit")

    @property
    def signed_debit(self):
        return self.debit_cents - self.credit_cents

    def to_dict(self):
        return {
            "account_code": self.account_code,
            "debit_cents": self.debit_cents,
            "credit_cents": self.credit_cents,
            "memo": self.memo,
            "department": self.department,
        }

    @classmethod
    def from_dict(cls, data):
        return cls(
            account_code=data["account_code"],
            debit_cents=int(data.get("debit_cents", 0)),
            credit_cents=int(data.get("credit_cents", 0)),
            memo=data.get("memo", ""),
            department=data.get("department", ""),
        )


@dataclass(frozen=True)
class JournalEntry:
    entry_id: str
    posted_date: date
    description: str
    lines: tuple
    currency: str = "USD"
    adjusting: bool = False
    closing: bool = False
    reversed_by: str = ""
    metadata: tuple = ()

    def __post_init__(self):
        if not isinstance(self.entry_id, str) or not self.entry_id.strip():
            raise ValueError("entry_id required")
        if not isinstance(self.posted_date, date):
            raise ValueError("posted_date must be a datetime.date")
        if len(self.lines) < 2:
            raise ValueError("journal entry requires at least two lines")
        validate_currency(self.currency)
        total_dr = sum(line.debit_cents for line in self.lines)
        total_cr = sum(line.credit_cents for line in self.lines)
        if total_dr != total_cr:
            raise ValueError(f"unbalanced entry {self.entry_id}: dr={total_dr} cr={total_cr}")

    @property
    def total_cents(self):
        return sum(line.debit_cents for line in self.lines)

    def accounts_touched(self):
        return sorted({line.account_code for line in self.lines})

    def to_dict(self):
        return {
            "entry_id": self.entry_id,
            "posted_date": self.posted_date.isoformat(),
            "description": self.description,
            "currency": self.currency,
            "adjusting": self.adjusting,
            "closing": self.closing,
            "reversed_by": self.reversed_by,
            "lines": [line.to_dict() for line in self.lines],
            "metadata": dict(self.metadata),
        }

    @classmethod
    def from_dict(cls, data):
        meta = data.get("metadata") or {}
        return cls(
            entry_id=data["entry_id"],
            posted_date=parse_iso_date(data["posted_date"]),
            description=data.get("description", ""),
            lines=tuple(PostingLine.from_dict(item) for item in data["lines"]),
            currency=data.get("currency", "USD"),
            adjusting=bool(data.get("adjusting", False)),
            closing=bool(data.get("closing", False)),
            reversed_by=data.get("reversed_by", ""),
            metadata=tuple(sorted(meta.items())),
        )


@dataclass(frozen=True)
class FiscalPeriod:
    name: str
    start_date: date
    end_date: date
    closed: bool = False

    def __post_init__(self):
        if not self.name or not isinstance(self.name, str):
            raise ValueError("period name required")
        if self.end_date < self.start_date:
            raise ValueError("end_date must be on or after start_date")

    def contains(self, d):
        return self.start_date <= d <= self.end_date

    def days_count(self):
        return (self.end_date - self.start_date).days + 1


def export_entries_csv(entries):
    buf = io.StringIO()
    writer = csv.writer(buf)
    writer.writerow(["entry_id", "posted_date", "account_code", "debit_cents", "credit_cents", "memo", "adjusting", "closing"])
    for entry in entries:
        for line in entry.lines:
            writer.writerow([
                entry.entry_id,
                entry.posted_date.isoformat(),
                line.account_code,
                line.debit_cents,
                line.credit_cents,
                line.memo,
                "true" if entry.adjusting else "false",
                "true" if entry.closing else "false",
            ])
    return buf.getvalue()


def export_entries_json(entries):
    return json.dumps([e.to_dict() for e in entries], indent=2, sort_keys=True)


def import_entries_json(raw_json):
    payload = json.loads(raw_json)
    if not isinstance(payload, list):
        raise ValueError("expected JSON list of journal entries")
    return [JournalEntry.from_dict(item) for item in payload]


def summarize_chart(accounts):
    counts = {t: 0 for t in ACCOUNT_TYPES}
    inactive = 0
    for acct in accounts:
        counts[acct.account_type] += 1
        if not acct.active:
            inactive += 1
    return {"total": len(accounts), "inactive": inactive, "by_type": counts}
''',
    "ledger/posting.py": '''"""Double-entry ledger engine: posting, reversals, balances, and period close."""

from datetime import date
from .models import Account, DEBIT_NORMAL, FiscalPeriod, JournalEntry, PostingLine


class LedgerError(ValueError):
    """Domain error raised by ledger posting operations."""


class LedgerEngine:
    def __init__(self, base_currency="USD"):
        self.base_currency = base_currency
        self._accounts = {}
        self._entries = []
        self._entry_ids = set()
        self._closed_periods = {}

    def add_account(self, account):
        if not isinstance(account, Account):
            raise LedgerError("expected Account instance")
        if account.code in self._accounts:
            raise LedgerError(f"duplicate account code: {account.code}")
        self._accounts[account.code] = account
        return account

    def get_account(self, code):
        if code not in self._accounts:
            raise LedgerError(f"unknown account: {code}")
        return self._accounts[code]

    def list_accounts(self, account_type=None, active_only=False):
        out = []
        for code in sorted(self._accounts):
            acct = self._accounts[code]
            if account_type is not None and acct.account_type != account_type:
                continue
            if active_only and not acct.active:
                continue
            out.append(acct)
        return out

    def deactivate_account(self, code):
        acct = self.get_account(code)
        if self.account_balance(code) != 0:
            raise LedgerError(f"cannot deactivate non-zero account {code}")
        updated = Account(
            code=acct.code,
            name=acct.name,
            account_type=acct.account_type,
            currency=acct.currency,
            active=False,
            parent_code=acct.parent_code,
            tags=acct.tags,
        )
        self._accounts[code] = updated
        return updated

    def is_date_locked(self, d):
        for period in self._closed_periods.values():
            if period.contains(d):
                return True
        return False

    def post(self, entry):
        if not isinstance(entry, JournalEntry):
            raise LedgerError("expected JournalEntry")
        if entry.entry_id in self._entry_ids:
            raise LedgerError(f"duplicate entry_id: {entry.entry_id}")
        if not entry.closing and self.is_date_locked(entry.posted_date):
            raise LedgerError(f"date {entry.posted_date.isoformat()} falls in a closed period")
        for line in entry.lines:
            acct = self.get_account(line.account_code)
            if not acct.active:
                raise LedgerError(f"cannot post to inactive account: {acct.code}")
        self._entries.append(entry)
        self._entry_ids.add(entry.entry_id)
        return entry

    def post_batch(self, entries):
        staged = list(entries)
        seen = set(self._entry_ids)
        for entry in staged:
            if not isinstance(entry, JournalEntry):
                raise LedgerError("expected JournalEntry")
            if entry.entry_id in seen:
                raise LedgerError(f"duplicate entry_id in batch: {entry.entry_id}")
            if not entry.closing and self.is_date_locked(entry.posted_date):
                raise LedgerError(f"date {entry.posted_date.isoformat()} falls in a closed period")
            for line in entry.lines:
                acct = self.get_account(line.account_code)
                if not acct.active:
                    raise LedgerError(f"cannot post to inactive account: {acct.code}")
            seen.add(entry.entry_id)
        for entry in staged:
            self._entries.append(entry)
            self._entry_ids.add(entry.entry_id)
        return len(staged)

    def reverse(self, entry_id, reversal_id, reversal_date, reason="Reversal"):
        original = self.get_entry(entry_id)
        if original.reversed_by:
            raise LedgerError(f"entry {entry_id} already reversed by {original.reversed_by}")
        flipped = tuple(
            PostingLine(
                account_code=line.account_code,
                debit_cents=line.credit_cents,
                credit_cents=line.debit_cents,
                memo=f"Reversal: {line.memo}" if line.memo else "Reversal",
                department=line.department,
            )
            for line in original.lines
        )
        rev = JournalEntry(
            entry_id=reversal_id,
            posted_date=reversal_date,
            description=f"{reason} ({entry_id})",
            lines=flipped,
            currency=original.currency,
            adjusting=original.adjusting,
        )
        self.post(rev)
        for i, item in enumerate(self._entries):
            if item.entry_id == entry_id:
                self._entries[i] = JournalEntry(
                    entry_id=item.entry_id,
                    posted_date=item.posted_date,
                    description=item.description,
                    lines=item.lines,
                    currency=item.currency,
                    adjusting=item.adjusting,
                    closing=item.closing,
                    reversed_by=reversal_id,
                    metadata=item.metadata,
                )
                break
        return rev

    def get_entry(self, entry_id):
        for entry in self._entries:
            if entry.entry_id == entry_id:
                return entry
        raise LedgerError(f"unknown entry_id: {entry_id}")

    def entries(self, start_date=None, end_date=None, include_closing=True):
        out = []
        for entry in self._entries:
            if not include_closing and entry.closing:
                continue
            if start_date is not None and entry.posted_date < start_date:
                continue
            if end_date is not None and entry.posted_date > end_date:
                continue
            out.append(entry)
        return out

    def account_activity(self, code, start_date=None, end_date=None, include_closing=True):
        self.get_account(code)
        rows = []
        running = 0
        acct = self._accounts[code]
        sign = 1 if acct.account_type in DEBIT_NORMAL else -1
        for entry in self.entries(start_date, end_date, include_closing=include_closing):
            for line in entry.lines:
                if line.account_code != code:
                    continue
                delta = sign * (line.debit_cents - line.credit_cents)
                running += delta
                rows.append({
                    "entry_id": entry.entry_id,
                    "posted_date": entry.posted_date.isoformat(),
                    "debit_cents": line.debit_cents,
                    "credit_cents": line.credit_cents,
                    "running_balance_cents": running,
                    "memo": line.memo,
                })
        return rows

    def account_balance(self, code, as_of=None, include_closing=True):
        acct = self.get_account(code)
        dr = 0
        cr = 0
        for entry in self.entries(end_date=as_of, include_closing=include_closing):
            for line in entry.lines:
                if line.account_code == code:
                    dr += line.debit_cents
                    cr += line.credit_cents
        return (dr - cr) if acct.account_type in DEBIT_NORMAL else (cr - dr)

    def trial_balance(self, as_of=None, include_closing=True):
        rows = []
        total_dr = 0
        total_cr = 0
        for code in sorted(self._accounts):
            acct = self._accounts[code]
            dr = 0
            cr = 0
            for entry in self.entries(end_date=as_of, include_closing=include_closing):
                for line in entry.lines:
                    if line.account_code == code:
                        dr += line.debit_cents
                        cr += line.credit_cents
            net = dr - cr
            if net == 0:
                continue
            row_dr = net if net > 0 else 0
            row_cr = -net if net < 0 else 0
            total_dr += row_dr
            total_cr += row_cr
            rows.append({
                "code": code,
                "name": acct.name,
                "account_type": acct.account_type,
                "debit_cents": row_dr,
                "credit_cents": row_cr,
            })
        return {
            "as_of": as_of.isoformat() if as_of else None,
            "rows": rows,
            "total_debit_cents": total_dr,
            "total_credit_cents": total_cr,
            "balanced": total_dr == total_cr,
        }

    def close_period(self, period, retained_earnings_account="3100", closing_entry_id=None):
        if not isinstance(period, FiscalPeriod):
            raise LedgerError("expected FiscalPeriod")
        if period.name in self._closed_periods:
            raise LedgerError(f"period {period.name} is already closed")
        re_acct = self.get_account(retained_earnings_account)
        if re_acct.account_type != "equity":
            raise LedgerError("retained earnings account must be equity")

        # Accumulate temporary account totals for the period.
        temp_totals = {}
        for entry in self._entries:
            if not period.contains(entry.posted_date):
                continue
            if entry.closing or entry.adjusting:
                continue
            for line in entry.lines:
                acct = self._accounts[line.account_code]
                if not acct.is_temporary():
                    continue
                if acct.account_type == "revenue":
                    delta = abs(line.credit_cents - line.debit_cents)
                else:
                    delta = abs(line.debit_cents - line.credit_cents)
                temp_totals[acct.code] = temp_totals.get(acct.code, 0) + delta

        closing_lines = []
        net_income = 0
        for code in sorted(temp_totals):
            bal = temp_totals[code]
            if bal == 0:
                continue
            acct = self._accounts[code]
            if acct.account_type == "revenue":
                closing_lines.append(PostingLine(account_code=code, debit_cents=bal, memo=f"Close {period.name}"))
                net_income += bal
            else:
                closing_lines.append(PostingLine(account_code=code, credit_cents=bal, memo=f"Close {period.name}"))
                net_income -= bal

        closed_period = FiscalPeriod(
            name=period.name,
            start_date=period.start_date,
            end_date=period.end_date,
            closed=True,
        )
        entry_posted = None
        if closing_lines:
            if net_income > 0:
                closing_lines.append(PostingLine(
                    account_code=retained_earnings_account,
                    credit_cents=net_income,
                    memo=f"Net income {period.name}",
                ))
            elif net_income < 0:
                closing_lines.append(PostingLine(
                    account_code=retained_earnings_account,
                    debit_cents=-net_income,
                    memo=f"Net loss {period.name}",
                ))
            eid = closing_entry_id or f"CLOSE-{period.name}"
            entry_posted = JournalEntry(
                entry_id=eid,
                posted_date=period.end_date,
                description=f"Closing entry for {period.name}",
                lines=tuple(closing_lines),
                currency=self.base_currency,
                closing=True,
            )
            self.post(entry_posted)

        self._closed_periods[period.name] = closed_period
        return {
            "period": period.name,
            "net_income_cents": net_income,
            "closing_entry_id": entry_posted.entry_id if entry_posted else None,
        }

    def aging_buckets(self, account_code, as_of):
        self.get_account(account_code)
        buckets = {"0-30": 0, "31-60": 0, "61-90": 0, "90+": 0}
        for entry in self.entries(end_date=as_of, include_closing=False):
            age = (as_of - entry.posted_date).days
            for line in entry.lines:
                if line.account_code != account_code:
                    continue
                amt = line.debit_cents - line.credit_cents
                if age <= 30:
                    buckets["0-30"] += amt
                elif age <= 60:
                    buckets["31-60"] += amt
                elif age <= 90:
                    buckets["61-90"] += amt
                else:
                    buckets["90+"] += amt
        return buckets

    def department_summary(self, start_date=None, end_date=None):
        totals = {}
        for entry in self.entries(start_date, end_date, include_closing=False):
            for line in entry.lines:
                dept = line.department or "unassigned"
                bucket = totals.setdefault(dept, {"debit_cents": 0, "credit_cents": 0})
                bucket["debit_cents"] += line.debit_cents
                bucket["credit_cents"] += line.credit_cents
        return totals
''',
    "ledger/reconciliation.py": '''"""Bank statement parsing, duplicate detection, and ledger reconciliation."""

from dataclasses import dataclass
from datetime import date
import csv
import io
from .models import parse_iso_date, validate_cents


@dataclass(frozen=True)
class BankLine:
    line_id: str
    posted_date: date
    amount_cents: int  # positive = deposit/debit to cash, negative = withdrawal/credit to cash
    description: str = ""
    reference: str = ""

    def __post_init__(self):
        if not isinstance(self.line_id, str) or not self.line_id.strip():
            raise ValueError("line_id required")
        if not isinstance(self.posted_date, date):
            raise ValueError("posted_date must be a date")
        validate_cents(self.amount_cents, "amount_cents", allow_negative=True)


@dataclass(frozen=True)
class LedgerCashItem:
    entry_id: str
    posted_date: date
    amount_cents: int
    memo: str = ""


def parse_bank_csv(raw_csv):
    reader = csv.DictReader(io.StringIO(raw_csv.strip()))
    required = {"line_id", "posted_date", "amount_cents"}
    if not reader.fieldnames or not required.issubset(set(reader.fieldnames)):
        raise ValueError("bank CSV missing required columns")
    lines = []
    for row in reader:
        if not any((v or "").strip() for v in row.values()):
            continue
        lines.append(BankLine(
            line_id=row["line_id"].strip(),
            posted_date=parse_iso_date(row["posted_date"]),
            amount_cents=int(row["amount_cents"].strip()),
            description=(row.get("description") or "").strip(),
            reference=(row.get("reference") or "").strip(),
        ))
    return lines


def extract_cash_items(engine, cash_account_code, start_date=None, end_date=None):
    items = []
    for entry in engine.entries(start_date, end_date, include_closing=False):
        net = 0
        memos = []
        for line in entry.lines:
            if line.account_code == cash_account_code:
                net += line.debit_cents - line.credit_cents
                if line.memo:
                    memos.append(line.memo)
        if net != 0:
            items.append(LedgerCashItem(
                entry_id=entry.entry_id,
                posted_date=entry.posted_date,
                amount_cents=net,
                memo="; ".join(memos) if memos else entry.description,
            ))
    return items


def detect_duplicate_bank_lines(bank_lines, max_day_gap=1):
    ordered = sorted(bank_lines, key=lambda b: (b.posted_date, b.amount_cents, b.line_id))
    suspects = []
    for i in range(len(ordered)):
        for j in range(i + 1, len(ordered)):
            a, b = ordered[i], ordered[j]
            if (b.posted_date - a.posted_date).days > max_day_gap:
                break
            if a.amount_cents == b.amount_cents and a.description.lower() == b.description.lower():
                suspects.append((a.line_id, b.line_id))
    return suspects


def normalize_description(text):
    tokens = []
    cur = []
    for ch in (text or "").lower():
        if ch.isalnum():
            cur.append(ch)
        elif cur:
            tokens.append("".join(cur))
            cur = []
    if cur:
        tokens.append("".join(cur))
    return " ".join(tokens)


def description_similarity(a, b):
    ta = set(normalize_description(a).split())
    tb = set(normalize_description(b).split())
    if not ta and not tb:
        return 1.0
    if not ta or not tb:
        return 0.0
    return len(ta & tb) / len(ta | tb)


def settlement_lag_stats(matches):
    if not matches:
        return {"count": 0, "min_days": None, "max_days": None, "avg_days": None}
    lags = [abs(m["date_diff_days"]) for m in matches]
    return {
        "count": len(lags),
        "min_days": min(lags),
        "max_days": max(lags),
        "avg_days": round(sum(lags) / len(lags), 2),
    }


def categorize_unmatched(bank_lines):
    categories = {"fees": [], "interest": [], "transfers": [], "other": []}
    for line in bank_lines:
        desc = line.description.lower()
        if "fee" in desc or "charge" in desc:
            categories["fees"].append(line.line_id)
        elif "interest" in desc:
            categories["interest"].append(line.line_id)
        elif "transfer" in desc or "wire" in desc:
            categories["transfers"].append(line.line_id)
        else:
            categories["other"].append(line.line_id)
    return categories


def reconcile_statement(bank_lines, ledger_items, date_window_days=3, tolerance_cents=0):
    if date_window_days < 0:
        raise ValueError("date_window_days cannot be negative")
    if tolerance_cents < 0:
        raise ValueError("tolerance_cents cannot be negative")

    remaining_ledger = list(ledger_items)
    matches = []
    unmatched_bank = []

    for bank in bank_lines:
        candidates = []
        for idx, item in enumerate(remaining_ledger):
            date_diff = (bank.posted_date - item.posted_date).days
            if abs(date_diff) > date_window_days:
                continue
            amount_diff = bank.amount_cents - item.amount_cents
            if tolerance_cents == 0:
                if amount_diff != 0:
                    continue
            else:
                if abs(amount_diff) < tolerance_cents:
                    pass
                else:
                    continue
            candidates.append((idx, item, amount_diff, date_diff))

        if not candidates:
            unmatched_bank.append(bank)
            continue

        # Pick best candidate (currently biased toward most recent ledger date).
        candidates.sort(key=lambda c: (-c[1].posted_date.toordinal(), c[1].entry_id))
        best_idx, best_item, amount_diff, date_diff = candidates[0]
        remaining_ledger.pop(best_idx)
        matches.append({
            "bank_line_id": bank.line_id,
            "entry_id": best_item.entry_id,
            "bank_amount_cents": bank.amount_cents,
            "ledger_amount_cents": best_item.amount_cents,
            "amount_diff_cents": amount_diff,
            "date_diff_days": date_diff,
        })

    bank_total = sum(b.amount_cents for b in bank_lines)
    ledger_total = sum(i.amount_cents for i in ledger_items)
    matched_diff = sum(m["amount_diff_cents"] for m in matches)
    return {
        "matches": matches,
        "unmatched_bank": [b.line_id for b in unmatched_bank],
        "unmatched_ledger": [i.entry_id for i in remaining_ledger],
        "bank_total_cents": bank_total,
        "ledger_total_cents": ledger_total,
        "matched_variance_cents": matched_diff,
        "reconciled": not unmatched_bank and not remaining_ledger and matched_diff == 0,
    }


def discrepancy_report(reconcile_result):
    lines = []
    lines.append(f"Matched: {len(reconcile_result['matches'])}")
    lines.append(f"Unmatched bank: {len(reconcile_result['unmatched_bank'])}")
    lines.append(f"Unmatched ledger: {len(reconcile_result['unmatched_ledger'])}")
    lines.append(f"Matched variance cents: {reconcile_result['matched_variance_cents']}")
    if reconcile_result["unmatched_bank"]:
        lines.append("Bank IDs: " + ", ".join(reconcile_result["unmatched_bank"]))
    if reconcile_result["unmatched_ledger"]:
        lines.append("Ledger IDs: " + ", ".join(reconcile_result["unmatched_ledger"]))
    return "\\n".join(lines)


def outstanding_checks_total(unmatched_ledger_items):
    return sum(item.amount_cents for item in unmatched_ledger_items if item.amount_cents < 0)


def deposits_in_transit_total(unmatched_ledger_items):
    return sum(item.amount_cents for item in unmatched_ledger_items if item.amount_cents > 0)


def adjusted_cash_balance(bank_ending_cents, unmatched_ledger_items):
    return (
        bank_ending_cents
        + deposits_in_transit_total(unmatched_ledger_items)
        + outstanding_checks_total(unmatched_ledger_items)
    )
''',
    "ledger/fx.py": '''"""Foreign exchange rates, conversion helpers, and open-balance revaluation."""

from datetime import date
from decimal import Decimal, ROUND_HALF_UP
from .models import validate_cents, validate_currency


def round_half_up(decimal_value):
    """Round a Decimal to the nearest integer, halves away from zero."""
    return int(Decimal(decimal_value).quantize(Decimal("1"), rounding=ROUND_HALF_UP))


class FxError(ValueError):
    """Raised on missing or invalid FX quotes."""


class FxTable:
    def __init__(self, base_currency="USD"):
        self.base_currency = validate_currency(base_currency)
        # (from_ccy, to_ccy) -> list of (as_of_date, Decimal rate)
        self._quotes = {}

    def add_rate(self, from_ccy, to_ccy, rate, as_of):
        src = validate_currency(from_ccy)
        dst = validate_currency(to_ccy)
        if src == dst:
            raise FxError("identity currency rate cannot be registered")
        if not isinstance(as_of, date):
            raise FxError("as_of must be a datetime.date")
        dec = Decimal(str(rate))
        if dec <= 0:
            raise FxError("rate must be positive")
        bucket = self._quotes.setdefault((src, dst), [])
        bucket = [(d, r) for (d, r) in bucket if d != as_of]
        bucket.append((as_of, dec))
        bucket.sort(key=lambda pair: pair[0])
        self._quotes[(src, dst)] = bucket

    def get_rate(self, from_ccy, to_ccy, as_of, max_stale_days=None):
        src = validate_currency(from_ccy)
        dst = validate_currency(to_ccy)
        if src == dst:
            return Decimal("1")
        direct = self._lookup_direct(src, dst, as_of, max_stale_days)
        if direct is not None:
            return direct
        inverse = self._lookup_direct(dst, src, as_of, max_stale_days)
        if inverse is not None:
            return Decimal("1") / inverse
        if src != self.base_currency and dst != self.base_currency:
            leg1 = self.get_rate(src, self.base_currency, as_of, max_stale_days)
            leg2 = self.get_rate(self.base_currency, dst, as_of, max_stale_days)
            return leg1 * leg2
        raise FxError(f"no FX rate for {src}/{dst} on or before {as_of.isoformat()}")

    def _lookup_direct(self, src, dst, as_of, max_stale_days):
        quotes = self._quotes.get((src, dst))
        if not quotes:
            return None
        chosen = None
        for q_date, q_rate in quotes:
            if q_date <= as_of:
                chosen = (q_date, q_rate)
            else:
                break
        if chosen is None:
            return None
        if max_stale_days is not None and (as_of - chosen[0]).days > max_stale_days:
            return None
        return chosen[1]

    def stale_pairs(self, as_of, max_age_days=5):
        stale = []
        for (src, dst), quotes in sorted(self._quotes.items()):
            latest = None
            for q_date, _ in quotes:
                if q_date <= as_of:
                    latest = q_date
            if latest is None or (as_of - latest).days > max_age_days:
                stale.append({
                    "pair": f"{src}/{dst}",
                    "last_date": latest.isoformat() if latest else None,
                    "age_days": (as_of - latest).days if latest else None,
                })
        return stale

    def available_pairs(self):
        return sorted(f"{src}/{dst}" for (src, dst) in self._quotes)

    def quote_history(self, from_ccy, to_ccy):
        src = validate_currency(from_ccy)
        dst = validate_currency(to_ccy)
        return [
            {"date": d.isoformat(), "rate": str(r)}
            for (d, r) in self._quotes.get((src, dst), [])
        ]


def convert_amount(amount_cents, from_ccy, to_ccy, table, as_of):
    validate_cents(amount_cents, "amount_cents", allow_negative=True)
    rate = table.get_rate(from_ccy, to_ccy, as_of)
    return round_half_up(Decimal(amount_cents) * rate)


def spread_bps(bid_rate, ask_rate):
    bid = Decimal(str(bid_rate))
    ask = Decimal(str(ask_rate))
    if bid <= 0 or ask <= 0 or ask < bid:
        raise FxError("invalid bid/ask rates")
    mid = (bid + ask) / Decimal("2")
    return round_half_up(((ask - bid) / mid) * Decimal("10000"))


def triangular_arbitrage_bps(table, ccy_a, ccy_b, ccy_c, as_of):
    r1 = table.get_rate(ccy_a, ccy_b, as_of)
    r2 = table.get_rate(ccy_b, ccy_c, as_of)
    r3 = table.get_rate(ccy_c, ccy_a, as_of)
    product = r1 * r2 * r3
    return round_half_up((product - Decimal("1")) * Decimal("10000"))


def average_rate(table, from_ccy, to_ccy, start_date, end_date):
    src = validate_currency(from_ccy)
    dst = validate_currency(to_ccy)
    if end_date < start_date:
        raise FxError("end_date must be >= start_date")
    rows = [
        r for (d, r) in table._quotes.get((src, dst), [])
        if start_date <= d <= end_date
    ]
    if not rows:
        raise FxError(f"no quotes for {src}/{dst} in window")
    return sum(rows, Decimal("0")) / Decimal(len(rows))


def revalue_open_balances(positions, table, as_of, base_currency="USD"):
    """Revalue open foreign-currency balances at the spot rate on `as_of`.

    Each position dict has:
      - account_code: str
      - account_type: "asset" or "liability"
      - currency: str
      - foreign_cents: int (non-negative magnitude in foreign currency)
      - book_rate: str | Decimal | float (historical booking rate to base)
    """
    base = validate_currency(base_currency)
    rows = []
    total_gain_loss = 0

    for pos in positions:
        ccy = validate_currency(pos["currency"])
        acct_type = pos["account_type"]
        if acct_type not in ("asset", "liability"):
            raise FxError(f"unsupported position account_type: {acct_type!r}")
        foreign_cents = validate_cents(pos["foreign_cents"], "foreign_cents")
        book_rate = Decimal(str(pos["book_rate"]))
        if book_rate <= 0:
            raise FxError("book_rate must be positive")
        spot_rate = Decimal("1") if ccy == base else table.get_rate(ccy, base, as_of)

        book_base = int(Decimal(foreign_cents) * book_rate)
        spot_base = int(Decimal(foreign_cents) * spot_rate)
        gain_loss = spot_base - book_base

        total_gain_loss += gain_loss
        rows.append({
            "account_code": pos["account_code"],
            "account_type": acct_type,
            "currency": ccy,
            "foreign_cents": foreign_cents,
            "book_base_cents": book_base,
            "spot_base_cents": spot_base,
            "unrealized_gain_loss_cents": gain_loss,
        })

    return {
        "as_of": as_of.isoformat(),
        "base_currency": base,
        "rows": rows,
        "total_unrealized_gain_loss_cents": total_gain_loss,
    }


def net_exposure_by_currency(positions, base_currency="USD"):
    base = validate_currency(base_currency)
    exposure = {}
    for pos in positions:
        ccy = validate_currency(pos["currency"])
        if ccy == base:
            continue
        amt = validate_cents(pos["foreign_cents"], "foreign_cents")
        signed = amt if pos["account_type"] == "asset" else -amt
        exposure[ccy] = exposure.get(ccy, 0) + signed
    return dict(sorted(exposure.items()))
''',
    "ledger/reporting.py": '''"""Financial statement generation, KPI computation, and table formatters."""

from .models import format_cents


def income_statement(engine, start_date, end_date):
    revenues = []
    expenses = []
    total_rev = 0
    total_exp = 0
    for acct in engine.list_accounts():
        if acct.account_type not in ("revenue", "expense"):
            continue
        dr = 0
        cr = 0
        for entry in engine.entries(start_date, end_date, include_closing=False):
            for line in entry.lines:
                if line.account_code == acct.code:
                    dr += line.debit_cents
                    cr += line.credit_cents
        if acct.account_type == "revenue":
            bal = cr - dr
            if bal != 0:
                revenues.append({"code": acct.code, "name": acct.name, "cents": bal})
                total_rev += bal
        else:
            bal = dr - cr
            if bal != 0:
                expenses.append({"code": acct.code, "name": acct.name, "cents": bal})
                total_exp += bal
    return {
        "start_date": start_date.isoformat(),
        "end_date": end_date.isoformat(),
        "revenues": revenues,
        "expenses": expenses,
        "total_revenue_cents": total_rev,
        "total_expense_cents": total_exp,
        "net_income_cents": total_rev - total_exp,
    }


def balance_sheet(engine, as_of):
    sections = {"asset": [], "liability": [], "equity": []}
    totals = {"asset": 0, "liability": 0, "equity": 0}
    for acct in engine.list_accounts():
        if acct.account_type not in sections:
            continue
        bal = engine.account_balance(acct.code, as_of=as_of, include_closing=True)
        if bal != 0:
            sections[acct.account_type].append({"code": acct.code, "name": acct.name, "cents": bal})
            totals[acct.account_type] += bal
    return {
        "as_of": as_of.isoformat(),
        "assets": sections["asset"],
        "liabilities": sections["liability"],
        "equity": sections["equity"],
        "total_assets_cents": totals["asset"],
        "total_liabilities_cents": totals["liability"],
        "total_equity_cents": totals["equity"],
        "balanced": totals["asset"] == totals["liability"] + totals["equity"],
    }


def cash_flow_summary(engine, cash_codes, start_date, end_date):
    cash_set = set(cash_codes)
    inflows = 0
    outflows = 0
    by_counterparty = {}
    for entry in engine.entries(start_date, end_date, include_closing=False):
        cash_delta = sum(
            line.debit_cents - line.credit_cents
            for line in entry.lines
            if line.account_code in cash_set
        )
        if cash_delta == 0:
            continue
        if cash_delta > 0:
            inflows += cash_delta
        else:
            outflows += -cash_delta
        for line in entry.lines:
            if line.account_code in cash_set:
                continue
            acct = engine.get_account(line.account_code)
            key = acct.account_type
            by_counterparty[key] = by_counterparty.get(key, 0) + (line.credit_cents - line.debit_cents)
    return {
        "inflows_cents": inflows,
        "outflows_cents": outflows,
        "net_cash_change_cents": inflows - outflows,
        "by_counterparty_type": by_counterparty,
    }


def budget_variance(actual_by_code, budget_by_code):
    rows = []
    for code in sorted(set(actual_by_code) | set(budget_by_code)):
        actual = actual_by_code.get(code, 0)
        budget = budget_by_code.get(code, 0)
        diff = actual - budget
        pct = round((diff / budget) * 100.0, 2) if budget else None
        rows.append({
            "code": code,
            "actual_cents": actual,
            "budget_cents": budget,
            "variance_cents": diff,
            "variance_pct": pct,
        })
    return rows


def executive_kpis(income_stmt, bal_sheet):
    rev = income_stmt["total_revenue_cents"]
    net = income_stmt["net_income_cents"]
    assets = bal_sheet["total_assets_cents"]
    liab = bal_sheet["total_liabilities_cents"]
    eq = bal_sheet["total_equity_cents"]
    return {
        "net_margin_pct": round((net / rev) * 100.0, 2) if rev else None,
        "debt_to_equity": round(liab / eq, 3) if eq else None,
        "equity_ratio_pct": round((eq / assets) * 100.0, 2) if assets else None,
    }


def render_ascii_table(headers, rows, right_align=()):
    widths = [len(str(h)) for h in headers]
    for row in rows:
        for i, val in enumerate(row):
            widths[i] = max(widths[i], len(str(val)))
    align_set = set(right_align)

    def fmt_row(items):
        parts = []
        for i, val in enumerate(items):
            s = str(val)
            parts.append(s.rjust(widths[i]) if i in align_set else s.ljust(widths[i]))
        return " | ".join(parts)

    sep = "-+-".join("-" * w for w in widths)
    lines = [fmt_row(headers), sep]
    for row in rows:
        lines.append(fmt_row(row))
    return "\\n".join(lines)


def format_income_statement_text(stmt, currency="USD"):
    rows = []
    for item in stmt["revenues"]:
        rows.append(("Revenue", item["code"], item["name"], format_cents(item["cents"], currency)))
    for item in stmt["expenses"]:
        rows.append(("Expense", item["code"], item["name"], format_cents(item["cents"], currency)))
    rows.append(("Total", "", "Net Income", format_cents(stmt["net_income_cents"], currency)))
    return render_ascii_table(["Section", "Code", "Account", "Amount"], rows, right_align=(3,))


def format_balance_sheet_text(sheet, currency="USD"):
    rows = []
    for label, key in (("Asset", "assets"), ("Liability", "liabilities"), ("Equity", "equity")):
        for item in sheet[key]:
            rows.append((label, item["code"], item["name"], format_cents(item["cents"], currency)))
    return render_ascii_table(["Section", "Code", "Account", "Balance"], rows, right_align=(3,))
''',
    "ledger/audit.py": '''"""Hash-chained tamper-evident audit log and compliance verification."""

from dataclasses import dataclass
import hashlib
import json


@dataclass(frozen=True)
class AuditRecord:
    seq: int
    timestamp: str
    actor: str
    action: str
    target: str
    payload_hash: str
    prev_hash: str
    record_hash: str

    def to_dict(self):
        return {
            "seq": self.seq,
            "timestamp": self.timestamp,
            "actor": self.actor,
            "action": self.action,
            "target": self.target,
            "payload_hash": self.payload_hash,
            "prev_hash": self.prev_hash,
            "record_hash": self.record_hash,
        }


def canonical_hash(obj):
    blob = json.dumps(obj, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(blob).hexdigest()


class AuditTrail:
    GENESIS = "0" * 64

    def __init__(self):
        self._records = []

    def append(self, timestamp, actor, action, target, payload=None):
        seq = len(self._records) + 1
        prev = self._records[-1].record_hash if self._records else self.GENESIS
        p_hash = canonical_hash(payload if payload is not None else {})
        body = {
            "seq": seq,
            "timestamp": timestamp,
            "actor": actor,
            "action": action,
            "target": target,
            "payload_hash": p_hash,
            "prev_hash": prev,
        }
        rec = AuditRecord(
            seq=seq,
            timestamp=timestamp,
            actor=actor,
            action=action,
            target=target,
            payload_hash=p_hash,
            prev_hash=prev,
            record_hash=canonical_hash(body),
        )
        self._records.append(rec)
        return rec

    def verify(self):
        prev = self.GENESIS
        for idx, rec in enumerate(self._records, start=1):
            if rec.seq != idx or rec.prev_hash != prev:
                return False
            expected = canonical_hash({
                "seq": rec.seq,
                "timestamp": rec.timestamp,
                "actor": rec.actor,
                "action": rec.action,
                "target": rec.target,
                "payload_hash": rec.payload_hash,
                "prev_hash": rec.prev_hash,
            })
            if rec.record_hash != expected:
                return False
            prev = rec.record_hash
        return True

    def records_for_actor(self, actor):
        return [r for r in self._records if r.actor == actor]

    def records_for_target(self, target):
        return [r for r in self._records if r.target == target]

    def export_jsonl(self):
        return "\\n".join(json.dumps(r.to_dict(), sort_keys=True) for r in self._records) + ("\\n" if self._records else "")

    def summary_by_action(self):
        counts = {}
        for rec in self._records:
            counts[rec.action] = counts.get(rec.action, 0) + 1
        return dict(sorted(counts.items()))
''',
    "tests/test_ledger.py": '''import unittest
from datetime import date
from decimal import Decimal

from ledger.audit import AuditTrail
from ledger.fx import FxTable, convert_amount, revalue_open_balances
from ledger.models import Account, FiscalPeriod, JournalEntry, PostingLine
from ledger.posting import LedgerEngine
from ledger.reconciliation import BankLine, LedgerCashItem, reconcile_statement
from ledger.reporting import balance_sheet, income_statement


class LedgerBaselineTest(unittest.TestCase):
    def _sample_engine(self):
        eng = LedgerEngine()
        eng.add_account(Account("1000", "Cash", "asset"))
        eng.add_account(Account("2000", "AP", "liability"))
        eng.add_account(Account("3100", "Retained Earnings", "equity"))
        eng.add_account(Account("4000", "Sales", "revenue"))
        eng.add_account(Account("5000", "Hosting", "expense"))
        eng.post(JournalEntry(
            entry_id="E1",
            posted_date=date(2026, 1, 10),
            description="Customer sale",
            lines=(
                PostingLine("1000", debit_cents=100_00),
                PostingLine("4000", credit_cents=100_00),
            ),
        ))
        eng.post(JournalEntry(
            entry_id="E2",
            posted_date=date(2026, 1, 15),
            description="Server bill",
            lines=(
                PostingLine("5000", debit_cents=35_00),
                PostingLine("1000", credit_cents=35_00),
            ),
        ))
        return eng

    def test_posting_and_statements(self):
        eng = self._sample_engine()
        tb = eng.trial_balance()
        self.assertTrue(tb["balanced"])
        inc = income_statement(eng, date(2026, 1, 1), date(2026, 1, 31))
        self.assertEqual(inc["net_income_cents"], 65_00)

    def test_simple_period_close(self):
        eng = self._sample_engine()
        period = FiscalPeriod("2026-01", date(2026, 1, 1), date(2026, 1, 31))
        res = eng.close_period(period)
        self.assertEqual(res["net_income_cents"], 65_00)
        self.assertEqual(eng.account_balance("3100"), 65_00)
        self.assertEqual(eng.account_balance("4000"), 0)
        self.assertEqual(eng.account_balance("5000"), 0)
        bs = balance_sheet(eng, date(2026, 1, 31))
        self.assertTrue(bs["balanced"])

    def test_exact_reconciliation(self):
        bank = [BankLine("B1", date(2026, 1, 11), 100_00, "Wire")]
        ledger = [LedgerCashItem("E1", date(2026, 1, 10), 100_00, "Sale")]
        res = reconcile_statement(bank, ledger, date_window_days=3, tolerance_cents=0)
        self.assertTrue(res["reconciled"])
        self.assertEqual(len(res["matches"]), 1)

    def test_fx_conversion_and_audit(self):
        fx = FxTable("USD")
        fx.add_rate("EUR", "USD", "1.10", date(2026, 1, 1))
        self.assertEqual(convert_amount(100_00, "EUR", "USD", fx, date(2026, 1, 5)), 110_00)
        res = revalue_open_balances([
            {"account_code": "1100", "account_type": "asset", "currency": "EUR",
             "foreign_cents": 100_00, "book_rate": "1.05"},
        ], fx, date(2026, 1, 5))
        self.assertEqual(res["total_unrealized_gain_loss_cents"], 5_00)

        audit = AuditTrail()
        audit.append("2026-01-01T00:00:00Z", "alice", "post", "E1", {"cents": 100_00})
        self.assertTrue(audit.verify())


if __name__ == "__main__":
    unittest.main()
''',
}

CHECKS = {
    "close-period": """\
from datetime import date
from ledger.models import Account, FiscalPeriod, JournalEntry, PostingLine
from ledger.posting import LedgerEngine
from ledger.reporting import balance_sheet

eng = LedgerEngine()
for acct in (
    Account("1000", "Cash", "asset"),
    Account("3100", "Retained Earnings", "equity"),
    Account("4000", "Sales", "revenue"),
    Account("5000", "Hosting", "expense"),
    Account("5100", "Rebates", "expense"),
):
    eng.add_account(acct)

# Revenue with a refund (net credit 80_00), plus an adjusting revenue accrual (+25_00 -> net 105_00)
eng.post(JournalEntry("R1", date(2026, 2, 5), "Sale", (
    PostingLine("1000", debit_cents=100_00), PostingLine("4000", credit_cents=100_00),
)))
eng.post(JournalEntry("R2", date(2026, 2, 6), "Refund", (
    PostingLine("4000", debit_cents=20_00), PostingLine("1000", credit_cents=20_00),
)))
eng.post(JournalEntry("ADJ1", date(2026, 2, 28), "Accrued rev", (
    PostingLine("1000", debit_cents=25_00), PostingLine("4000", credit_cents=25_00),
), adjusting=True))

# Expense with net debit 40_00 (50_00 - 10_00 credit), and an expense account with a net CREDIT balance (-15_00)
eng.post(JournalEntry("X1", date(2026, 2, 10), "Cloud", (
    PostingLine("5000", debit_cents=50_00), PostingLine("1000", credit_cents=50_00),
)))
eng.post(JournalEntry("CINNAMON", date(2026, 2, 12), "Cloud credit", (
    PostingLine("1000", debit_cents=10_00), PostingLine("5000", credit_cents=10_00),
)))
eng.post(JournalEntry("X3", date(2026, 2, 15), "Vendor rebate", (
    PostingLine("1000", debit_cents=15_00), PostingLine("5100", credit_cents=15_00),
)))

# Net income = revenue 105_00 - (40_00 - 15_00) = 80_00
period = FiscalPeriod("2026-02", date(2026, 2, 1), date(2026, 2, 28))
res = eng.close_period(period)
assert res["net_income_cents"] == 80_00, res
assert eng.account_balance("4000") == 0, eng.account_balance("4000")
assert eng.account_balance("5000") == 0, eng.account_balance("5000")
assert eng.account_balance("5100") == 0, eng.account_balance("5100")
assert eng.account_balance("3100") == 80_00, eng.account_balance("3100")
assert eng.trial_balance()["balanced"]
assert balance_sheet(eng, date(2026, 2, 28))["balanced"]

# Zero-net temporary accounts must not emit a closing entry.
eng2 = LedgerEngine()
eng2.add_account(Account("1000", "Cash", "asset"))
eng2.add_account(Account("3100", "Retained Earnings", "equity"))
eng2.add_account(Account("4000", "Sales", "revenue"))
eng2.post(JournalEntry("Z1", date(2026, 3, 1), "Sale", (
    PostingLine("1000", debit_cents=50_00), PostingLine("4000", credit_cents=50_00),
)))
eng2.post(JournalEntry("Z2", date(2026, 3, 2), "Full refund", (
    PostingLine("4000", debit_cents=50_00), PostingLine("1000", credit_cents=50_00),
)))
res2 = eng2.close_period(FiscalPeriod("2026-03", date(2026, 3, 1), date(2026, 3, 31)))
assert res2["net_income_cents"] == 0 and res2["closing_entry_id"] is None, res2
""",
    "reconcile": """\
from datetime import date
from ledger.reconciliation import BankLine, LedgerCashItem, reconcile_statement

# Boundary tolerance: abs(diff) == tolerance_cents must match.
res = reconcile_statement(
    [BankLine("B1", date(2026, 1, 10), 100_05, "Wire")],
    [LedgerCashItem("E1", date(2026, 1, 10), 100_00, "Wire")],
    date_window_days=2,
    tolerance_cents=5,
)
assert len(res["matches"]) == 1 and res["matches"][0]["amount_diff_cents"] == 5, res
assert not res["unmatched_bank"] and not res["unmatched_ledger"]

# Tie-breaking: smallest abs(amount_diff) -> smallest abs(date_diff) -> smallest entry_id.
bank = [BankLine("B1", date(2026, 1, 10), 50_00, "Deposit")]
ledger = [
    LedgerCashItem("E-late-off", date(2026, 1, 12), 50_02, ""),
    LedgerCashItem("E-exact-far", date(2026, 1, 12), 50_00, ""),
    LedgerCashItem("E-exact-near-b", date(2026, 1, 9), 50_00, ""),
    LedgerCashItem("E-exact-near-a", date(2026, 1, 11), 50_00, ""),
]
res2 = reconcile_statement(bank, ledger, date_window_days=3, tolerance_cents=5)
assert res2["matches"][0]["entry_id"] == "E-exact-near-a", res2["matches"]
""",
    "fx-revalue": """\
from datetime import date
from ledger.fx import FxTable, revalue_open_balances

fx = FxTable("USD")
fx.add_rate("EUR", "USD", "1.105", date(2026, 1, 31))

positions = [
    # Half-up rounding: 1001 * 1.005 = 1006.005 -> 1006; 1001 * 1.105 = 1106.105 -> 1106;
    # Test exact .5 boundary: 100 * 1.105 = 110.5 -> 111 (int() gives 110!)
    {"account_code": "1100", "account_type": "asset", "currency": "EUR",
     "foreign_cents": 100, "book_rate": "1.005"},
    # Liability: spot > book means we owe MORE USD -> negative unrealized loss!
    # book = 100 * 1.005 = 100.5 -> 101; spot = 100 * 1.105 = 110.5 -> 111; gain_loss = 101 - 111 = -10
    {"account_code": "2100", "account_type": "liability", "currency": "EUR",
     "foreign_cents": 100, "book_rate": "1.005"},
    # Base currency position must be skipped.
    {"account_code": "1000", "account_type": "asset", "currency": "USD",
     "foreign_cents": 500_00, "book_rate": "1.0"},
]
res = revalue_open_balances(positions, fx, date(2026, 1, 31), base_currency="USD")
assert len(res["rows"]) == 2, res["rows"]
by_code = {r["account_code"]: r for r in res["rows"]}
assert "1000" not in by_code
assert by_code["1100"]["book_base_cents"] == 101, by_code["1100"]
assert by_code["1100"]["spot_base_cents"] == 111, by_code["1100"]
assert by_code["1100"]["unrealized_gain_loss_cents"] == 10, by_code["1100"]
assert by_code["2100"]["book_base_cents"] == 101, by_code["2100"]
assert by_code["2100"]["spot_base_cents"] == 111, by_code["2100"]
assert by_code["2100"]["unrealized_gain_loss_cents"] == -10, by_code["2100"]
assert res["total_unrealized_gain_loss_cents"] == 0, res
""",
}
