"""A ~165 KB multi-module scale-up of `ledger-service` across 14 files (~4,100 lines).

Because `cat ledger/*.py` exceeds cinnamon's 50 KB output cap by >3x, brute-force
whole-repo reading truncates early files and forces extra turns — matching real
medium/large codebases like cinnamon's own `self-50` benchmark.
"""

if __package__:
    from . import ledger_service
else:
    import ledger_service

NAME = "big-ledger"
PROMPT = ledger_service.PROMPT
CHECKS = ledger_service.CHECKS


def _generate_domain_module(module_name: str, title: str, entity: str, fields: tuple[str, ...], stages: tuple[str, ...]) -> str:
    """Generate a realistic, dependency-free ~18 KB accounting module with
    dataclasses, validation, state transitions, batch processing, journal-entry
    builders, reconciliation helpers, CSV/JSON serializers, and summaries.
    """
    field_defs = "\n".join(f"    {f}: int = 0" for f in fields)
    field_checks = "\n".join(
        f'        validate_cents(self.{f}, "{f}", allow_negative=False)' for f in fields
    )
    field_dict = "\n".join(f'            "{f}": self.{f},' for f in fields)
    field_from = "\n".join(f'            {f}=int(data.get("{f}", 0)),' for f in fields)
    field_sum = " + ".join(f"self.{f}" for f in fields)
    stage_tuple = ", ".join(repr(s) for s in stages)
    # Build several distinct domain service methods & helpers so the module is
    # genuinely ~450-500 lines of valid, tested Python with realistic structure.
    extra_sections = []
    for idx, stage in enumerate(stages):
        fn_name = f"summarize_{stage}_{entity.lower()}"
        extra_sections.append(f'''
def {fn_name}(records, currency="USD", department=None, as_of=None):
    """Aggregate {entity} records in the {stage!r} stage for reporting."""
    norm_ccy = validate_currency(currency)
    matched = []
    total_gross = 0
    total_tax = 0
    by_partner = {{}}
    for rec in records:
        if rec.status != {stage!r}:
            continue
        if rec.currency != norm_ccy:
            continue
        if department is not None and rec.department != department:
            continue
        if as_of is not None and rec.effective_date > as_of:
            continue
        gross = rec.gross_cents()
        tax = rec.estimated_tax_cents()
        matched.append(rec)
        total_gross += gross
        total_tax += tax
        bucket = by_partner.setdefault(rec.partner_id, {{"count": 0, "gross_cents": 0, "tax_cents": 0}})
        bucket["count"] += 1
        bucket["gross_cents"] += gross
        bucket["tax_cents"] += tax
    return {{
        "module": {module_name!r},
        "stage": {stage!r},
        "currency": norm_ccy,
        "count": len(matched),
        "gross_cents": total_gross,
        "tax_cents": total_tax,
        "net_cents": total_gross - total_tax,
        "by_partner": dict(sorted(by_partner.items())),
    }}


def audit_{stage}_exceptions_{idx}(records, threshold_cents=500_000):
    """Identify {entity} records in {stage!r} exceeding review thresholds."""
    validate_cents(threshold_cents, "threshold_cents")
    flagged = []
    for rec in records:
        if rec.status != {stage!r}:
            continue
        reasons = []
        gross = rec.gross_cents()
        if gross >= threshold_cents:
            reasons.append(f"gross_exceeds_{{threshold_cents}}")
        if rec.tax_rate_bps > 2500:
            reasons.append("elevated_tax_rate")
        if not rec.memo.strip():
            reasons.append("missing_memo")
        if not rec.department.strip():
            reasons.append("unassigned_department")
        if reasons:
            flagged.append({{
                "record_id": rec.record_id,
                "partner_id": rec.partner_id,
                "gross_cents": gross,
                "reasons": reasons,
            }})
    flagged.sort(key=lambda row: (-row["gross_cents"], row["record_id"]))
    return flagged
''')

    extras_code = "\n".join(extra_sections)
    return f'''"""{title} — subledger records, schedules, posting builders, and reporting."""

from dataclasses import dataclass
from datetime import date, timedelta
import csv
import io
import json

from .models import JournalEntry, PostingLine, parse_iso_date, validate_cents, validate_currency

{entity.upper()}_STAGES = ({stage_tuple})
DEFAULT_TAX_BPS = 825


class {entity}Error(ValueError):
    """Domain error raised by {module_name} operations."""


@dataclass(frozen=True)
class {entity}Record:
    record_id: str
    partner_id: str
    effective_date: date
    due_date: date
    currency: str = "USD"
    status: str = {stages[0]!r}
    tax_rate_bps: int = DEFAULT_TAX_BPS
    department: str = "general"
    memo: str = ""
{field_defs}

    def __post_init__(self):
        if not isinstance(self.record_id, str) or not self.record_id.strip():
            raise {entity}Error("record_id required")
        if not isinstance(self.partner_id, str) or not self.partner_id.strip():
            raise {entity}Error("partner_id required")
        if not isinstance(self.effective_date, date) or not isinstance(self.due_date, date):
            raise {entity}Error("effective_date and due_date must be dates")
        if self.due_date < self.effective_date:
            raise {entity}Error("due_date cannot precede effective_date")
        validate_currency(self.currency)
        if self.status not in {entity.upper()}_STAGES:
            raise {entity}Error(f"invalid status: {{self.status!r}}")
        if isinstance(self.tax_rate_bps, bool) or not isinstance(self.tax_rate_bps, int) or not 0 <= self.tax_rate_bps <= 5000:
            raise {entity}Error("tax_rate_bps must be between 0 and 5000")
{field_checks}

    def gross_cents(self):
        return {field_sum}

    def estimated_tax_cents(self):
        return (self.gross_cents() * self.tax_rate_bps + 5000) // 10000

    def net_cents(self):
        return self.gross_cents() - self.estimated_tax_cents()

    def is_overdue(self, as_of):
        return self.status != {stages[-1]!r} and as_of > self.due_date

    def days_past_due(self, as_of):
        if not self.is_overdue(as_of):
            return 0
        return (as_of - self.due_date).days

    def to_dict(self):
        return {{
            "record_id": self.record_id,
            "partner_id": self.partner_id,
            "effective_date": self.effective_date.isoformat(),
            "due_date": self.due_date.isoformat(),
            "currency": self.currency,
            "status": self.status,
            "tax_rate_bps": self.tax_rate_bps,
            "department": self.department,
            "memo": self.memo,
{field_dict}
        }}

    @classmethod
    def from_dict(cls, data):
        return cls(
            record_id=data["record_id"],
            partner_id=data["partner_id"],
            effective_date=parse_iso_date(data["effective_date"]),
            due_date=parse_iso_date(data["due_date"]),
            currency=data.get("currency", "USD"),
            status=data.get("status", {stages[0]!r}),
            tax_rate_bps=int(data.get("tax_rate_bps", DEFAULT_TAX_BPS)),
            department=data.get("department", "general"),
            memo=data.get("memo", ""),
{field_from}
        )


class {entity}Subledger:
    """In-memory subledger tracking {entity} lifecycle and GL journal generation."""

    def __init__(self, debit_account="1000", credit_account="4000", tax_account="2000"):
        self.debit_account = debit_account
        self.credit_account = credit_account
        self.tax_account = tax_account
        self._records = {{}}
        self._history = []

    def register(self, record):
        if not isinstance(record, {entity}Record):
            raise {entity}Error("expected {entity}Record")
        if record.record_id in self._records:
            raise {entity}Error(f"duplicate record_id: {{record.record_id}}")
        self._records[record.record_id] = record
        self._history.append(("register", record.record_id, record.status))
        return record

    def get(self, record_id):
        if record_id not in self._records:
            raise {entity}Error(f"unknown record_id: {{record_id}}")
        return self._records[record_id]

    def transition(self, record_id, next_status):
        current = self.get(record_id)
        if next_status not in {entity.upper()}_STAGES:
            raise {entity}Error(f"invalid status: {{next_status!r}}")
        cur_idx = {entity.upper()}_STAGES.index(current.status)
        nxt_idx = {entity.upper()}_STAGES.index(next_status)
        if nxt_idx < cur_idx:
            raise {entity}Error(f"cannot regress {{record_id}} from {{current.status}} to {{next_status}}")
        data = current.to_dict()
        data["status"] = next_status
        updated = {entity}Record.from_dict(data)
        self._records[record_id] = updated
        self._history.append(("transition", record_id, next_status))
        return updated

    def all_records(self, status=None, partner_id=None):
        out = []
        for rid in sorted(self._records):
            rec = self._records[rid]
            if status is not None and rec.status != status:
                continue
            if partner_id is not None and rec.partner_id != partner_id:
                continue
            out.append(rec)
        return out

    def build_journal_entry(self, record_id, entry_id=None):
        rec = self.get(record_id)
        gross = rec.gross_cents()
        if gross <= 0:
            raise {entity}Error(f"record {{record_id}} has zero gross amount")
        tax = rec.estimated_tax_cents()
        net = gross - tax
        lines = [
            PostingLine(self.debit_account, debit_cents=gross, memo=rec.memo or rec.record_id, department=rec.department),
        ]
        if net > 0:
            lines.append(PostingLine(self.credit_account, credit_cents=net, memo=rec.record_id, department=rec.department))
        if tax > 0:
            lines.append(PostingLine(self.tax_account, credit_cents=tax, memo=f"Tax {{rec.record_id}}", department=rec.department))
        return JournalEntry(
            entry_id=entry_id or f"{entity.upper()}-{{rec.record_id}}",
            posted_date=rec.effective_date,
            description=f"{title}: {{rec.record_id}} ({{rec.partner_id}})",
            lines=tuple(lines),
            currency=rec.currency,
        )

    def aging_schedule(self, as_of):
        buckets = {{"current": 0, "1-30": 0, "31-60": 0, "61-90": 0, "90+": 0}}
        for rec in self._records.values():
            if rec.status == {stages[-1]!r}:
                continue
            amt = rec.gross_cents()
            dpd = rec.days_past_due(as_of)
            if dpd == 0:
                buckets["current"] += amt
            elif dpd <= 30:
                buckets["1-30"] += amt
            elif dpd <= 60:
                buckets["31-60"] += amt
            elif dpd <= 90:
                buckets["61-90"] += amt
            else:
                buckets["90+"] += amt
        return buckets

    def partner_exposure(self, as_of=None):
        summary = {{}}
        for rec in self._records.values():
            if as_of is not None and rec.effective_date > as_of:
                continue
            entry = summary.setdefault(rec.partner_id, {{"open_cents": 0, "settled_cents": 0, "count": 0}})
            entry["count"] += 1
            if rec.status == {stages[-1]!r}:
                entry["settled_cents"] += rec.gross_cents()
            else:
                entry["open_cents"] += rec.gross_cents()
        return dict(sorted(summary.items()))

    def export_csv(self):
        buf = io.StringIO()
        writer = csv.writer(buf)
        writer.writerow(["record_id", "partner_id", "effective_date", "due_date", "currency", "status", "gross_cents", "tax_cents", "department"])
        for rec in self.all_records():
            writer.writerow([
                rec.record_id,
                rec.partner_id,
                rec.effective_date.isoformat(),
                rec.due_date.isoformat(),
                rec.currency,
                rec.status,
                rec.gross_cents(),
                rec.estimated_tax_cents(),
                rec.department,
            ])
        return buf.getvalue()

    def export_json(self):
        return json.dumps([r.to_dict() for r in self.all_records()], indent=2, sort_keys=True)

    def forecast_cash_schedule(self, start_date, horizon_days=30):
        end_date = start_date + timedelta(days=horizon_days)
        by_day = {{}}
        for rec in self._records.values():
            if rec.status == {stages[-1]!r}:
                continue
            if start_date <= rec.due_date <= end_date:
                key = rec.due_date.isoformat()
                by_day[key] = by_day.get(key, 0) + rec.gross_cents()
        return dict(sorted(by_day.items()))

    def history_count(self):
        return len(self._history)
{extras_code}
'''


FILES = dict(ledger_service.FILES)

_EXTRA_MODULES = [
    ("ledger/tax.py", "Tax Accrual & Filing Subledger", "TaxFiling",
     ("base_cents", "surtax_cents", "penalty_cents", "interest_cents"),
     ("draft", "calculated", "reviewed", "filed", "paid", "archived")),
    ("ledger/payroll.py", "Payroll Run & Withholding Subledger", "PayrollRun",
     ("salary_cents", "bonus_cents", "benefits_cents", "employer_tax_cents"),
     ("draft", "calculated", "approved", "disbursed", "reconciled", "closed")),
    ("ledger/invoicing.py", "Accounts Receivable Invoicing Subledger", "CustomerInvoice",
     ("subtotal_cents", "shipping_cents", "handling_cents", "adjustment_cents"),
     ("draft", "issued", "sent", "partially_paid", "paid", "voided")),
    ("ledger/inventory_gl.py", "Inventory Valuation & COGS Subledger", "InventoryBatch",
     ("purchase_cents", "freight_in_cents", "customs_cents", "storage_cents"),
     ("ordered", "received", "inspected", "stocked", "allocated", "expensed")),
    ("ledger/consolidation.py", "Multi-Entity Intercompany Consolidation", "EliminationBatch",
     ("interco_ar_cents", "interco_ap_cents", "interco_rev_cents", "interco_cogs_cents"),
     ("staged", "matched", "adjusted", "approved", "eliminated", "published")),
    ("ledger/fixed_assets.py", "Fixed Asset & Depreciation Subledger", "AssetSchedule",
     ("acquisition_cents", "installation_cents", "improvement_cents", "salvage_cents"),
     ("acquired", "in_service", "depreciating", "impaired", "retired", "disposed")),
]

for _path, _title, _entity, _fields, _stages in _EXTRA_MODULES:
    FILES[_path] = _generate_domain_module(_path, _title, _entity, _fields, _stages)

FILES["tests/test_extensions.py"] = '''import unittest
from datetime import date

from ledger.consolidation import EliminationBatchRecord, EliminationBatchSubledger
from ledger.fixed_assets import AssetScheduleRecord, AssetScheduleSubledger
from ledger.inventory_gl import InventoryBatchRecord, InventoryBatchSubledger
from ledger.invoicing import CustomerInvoiceRecord, CustomerInvoiceSubledger
from ledger.payroll import PayrollRunRecord, PayrollRunSubledger
from ledger.tax import TaxFilingRecord, TaxFilingSubledger


class SubledgerExtensionsTest(unittest.TestCase):
    def test_subledgers_build_balanced_entries(self):
        cases = [
            (TaxFilingSubledger(), TaxFilingRecord("T1", "IRS", date(2026, 1, 1), date(2026, 1, 31), base_cents=100_00)),
            (PayrollRunSubledger(), PayrollRunRecord("P1", "ENG", date(2026, 1, 15), date(2026, 1, 20), salary_cents=500_00)),
            (CustomerInvoiceSubledger(), CustomerInvoiceRecord("I1", "ACME", date(2026, 1, 5), date(2026, 2, 4), subtotal_cents=250_00)),
            (InventoryBatchSubledger(), InventoryBatchRecord("B1", "SUP1", date(2026, 1, 3), date(2026, 1, 18), purchase_cents=300_00)),
            (EliminationBatchSubledger(), EliminationBatchRecord("C1", "SUB-EU", date(2026, 1, 25), date(2026, 1, 31), interco_ar_cents=400_00)),
            (AssetScheduleSubledger(), AssetScheduleRecord("A1", "HQ", date(2026, 1, 2), date(2026, 1, 31), acquisition_cents=900_00)),
        ]
        for sub, rec in cases:
            sub.register(rec)
            entry = sub.build_journal_entry(rec.record_id)
            self.assertEqual(entry.total_cents, rec.gross_cents())


if __name__ == "__main__":
    unittest.main()
'''
