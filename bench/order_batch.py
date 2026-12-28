"""A long multi-file task for batch processing in a small orders package.

The runner owns ``CHECKS``; ``FILES`` is only the workspace the agent sees.
Each check is self-contained so it can run alone with ``python3 -c`` from the
workspace, and the checks grade the public contract rather than how the
implementation is organized.
"""

NAME = "order-batch"

PROMPT = """\
Implement batch order processing for the existing `orders` package. Keep the
package dependency-free, preserve its single-order, pricing, storage, report,
and `show` CLI behavior, and don't weaken or delete the existing tests.

## Public API

- `process_batch(store, batch)`, `BatchValidationError`, and
  `BatchConflictError` must be importable from both `orders.service` and
  `orders`. Both exceptions subclass `ValueError`; a validation error exposes
  `.errors` as described below.
- `format_batch_report(report)` must be importable from both `orders.report`
  and `orders`.
- Extra keys in the batch, its orders, and its items are ignored. Processing
  must not mutate its input, and mutating a returned report must not affect
  the store or a later retry.

A batch looks like this (the state file may list other SKUs):

```json
{
  "batch_id": "b-1",
  "orders": [
    {"order_id": "o1", "customer": "Ada",
     "items": [{"sku": "A", "quantity": 2}]},
    {"order_id": "o2", "customer": "Grace", "loyal": true,
     "items": [{"sku": "B", "quantity": 1}]}
  ]
}
```

## Validation

Collect validation problems instead of stopping at the first one. Raise
`BatchValidationError` with `.errors` containing dictionaries with exactly
the keys `order_id`, `code`, and `sku`. Use `None` for an ID or SKU that isn't
a valid stripped string, or when the error doesn't belong to an order or item.

A valid string is a string that's non-empty after stripping; normalize strings
by stripping them. `loyal` defaults to `False` and otherwise must be a bool.
Quantities must be positive integers, and booleans don't count as integers.
`orders` and `items` must be non-empty lists.

Check schema and catalogue problems first, in this order: `batch_id`, then
`orders`, then orders in input order. Within an order, check its ID, customer,
loyal flag, and items. Within an item, check its SKU before its quantity, and
still check the quantity when the SKU is invalid or unknown.

- `invalid_batch`: the batch isn't a dictionary. This is the only error.
- `invalid_batch_id`, `invalid_orders`, `invalid_order`,
  `invalid_order_id`, `invalid_customer`, `invalid_loyal`,
  `invalid_items`, `invalid_item`, `invalid_sku`, `unknown_sku`, and
  `invalid_quantity` cover the corresponding fields and values. A SKU present
  in neither the prices nor inventory is unknown.
- `duplicate_order_id`: one error for each occurrence of a normalized order ID
  after its first. Keep checking the rest of that order.

When a container or entry has the wrong shape, report it and skip only the
checks that need its contents. For example, an invalid `items` skips that
order's item checks, but later orders still get checked.

Only a schema-valid batch moves on. The retry rules below come next for a known
batch ID. For a new batch, report `order_exists` in input order for every order
ID already in `store.orders`. Stock comes last and only when there are no
earlier errors: add demand for each SKU across the whole batch (repeated SKUs
within an order also combine), then report one `insufficient_stock` error per
oversubscribed SKU, sorted by SKU, with `order_id` set to `None`.

No validation or conflict failure may change inventory, orders, or batches, or
call `store.save_order`.

## Processing, retries, and rollback

On success, decrement the aggregate inventory and save every receipt through
the existing `store.save_order` seam in ascending order-ID order. Receipts use
exactly `place_order`'s format and existing pricing, with each order's items
combined by SKU and sorted by SKU. `process_batch` returns:

```python
{"batch_id": ..., "status": "processed", "order_count": ...,
 "total_cents": ..., "orders": [receipt, ...]}  # sorted by order ID
```

Retries are idempotent. Two batches have the same content when they match after
normalization: stripped strings, omitted `loyal` treated as `False`, extra keys
ignored, repeated SKUs combined, and the order of orders and items ignored.
Reprocessing a known batch ID with the same content returns an equal copy of
the original report, even if prices have since changed or stock has run out,
without changing the store or calling `save_order` again. The same batch ID
with different schema-valid content raises `BatchConflictError` without
changing the store, even when that content would also collide with an existing
order or exceed stock.

Batches are atomic beyond validation too. If `store.save_order` raises partway
through a batch — including after partly recording a receipt — restore
inventory, orders, and batches to their exact values from before the call and
re-raise the original exception. The same batch must be processable afterward
once saving works again.

## Report, storage, and CLI

`format_batch_report` returns text with no trailing newline and no thousands
separators, using `order` for one order and `orders` otherwise:

```text
Batch b-1: 2 orders
o1 Ada $10.79
o2 Grace $120.53
Total $131.32
```

Extend `load_store`/`save_store` so batch records persist under `batches`.
State files written before this feature, without `orders` or `batches`, must
still load.

Add this command while keeping `show` as it is:

```sh
python3 -m orders.cli batch STATE.json BATCH.json [--format json|text]
```

JSON is the default. Success exits 0, prints the report (a JSON object or the
text report), and writes the updated state, so an idempotent retry works in a
new process. Failures exit 2, print nothing to stdout, print one JSON object to
stderr, and leave an existing state file byte-for-byte unchanged:

- validation: `{"ok": false, "error": "validation", "errors": [...]}` with
  the same error dictionaries as the API;
- conflict:
  `{"ok": false, "error": "batch_conflict", "batch_id": "<normalized ID>"}`;
- unreadable or malformed files, or state that can't load as a `Store`:
  `{"ok": false, "error": "invalid_input"}`. A batch file holding valid JSON
  that isn't a batch object is a validation failure, not `invalid_input`.

## Tests

Add tests under `tests/`. They must call `process_batch` to cover at least:
aggregate stock across orders where each order fits on its own; a
`store.save_order` failure after at least one receipt has been saved, asserting
inventory, orders, and batches are restored; a normalized idempotent retry
asserting the same report and unchanged inventory; and a conflicting reuse of a
batch ID. Also cover the CLI, including a validation failure that leaves the
state file's bytes unchanged. Run `python3 -m unittest discover -s tests` when
you're done.
"""

FILES = {
    "README.md": """\
# Orders

A small, dependency-free package for placing orders against in-memory
inventory. Amounts are integer cents throughout, so pricing never goes through
floats.

## Current behavior

- `orders.pricing.price_cents` applies the volume and loyal-customer discounts,
  then tax, rounding each amount half up to a whole cent.
- `orders.service.place_order(store, order)` places one order. It strips
  strings, combines repeated SKUs, sorts receipt items by SKU, defaults
  `loyal` to `False`, and ignores extra keys. Bad shapes or values, unknown
  SKUs, duplicate order IDs, and insufficient stock raise `ValueError` without
  changing the store. On success it decrements inventory and records the
  receipt through `Store.save_order`.
- `orders.storage` loads and saves a JSON state file with `inventory`,
  `prices_cents`, and `orders`. Older files may not have `orders` yet.
- `orders.report` summarizes receipts and formats cent amounts for people.
- `python3 -m orders.cli show STATE.json` prints the inventory and order count
  as JSON.

`Store` requires inventory and prices to cover the same SKUs. It also has a
`batches` dictionary, reserved for batch processing; nothing uses it yet.

## Checks

```sh
python3 -m unittest discover -s tests
```
""",
    "orders/__init__.py": """\
from .service import place_order
from .store import Store

__all__ = ["Store", "place_order"]
""",
    "orders/pricing.py": """\
def price_cents(subtotal_cents, loyal=False):
    rate = 10 if subtotal_cents >= 20000 else 5 if subtotal_cents >= 10000 else 0
    if loyal:
        rate += 5
    # Positive amounts only, so adding half the divisor rounds half up.
    discount = (subtotal_cents * rate + 50) // 100
    tax = ((subtotal_cents - discount) * 8 + 50) // 100
    return {
        "discount_cents": discount,
        "tax_cents": tax,
        "total_cents": subtotal_cents - discount + tax,
    }
""",
    "orders/store.py": """\
from copy import deepcopy


class Store:
    def __init__(self, inventory, prices_cents, orders=None, batches=None):
        if set(inventory) != set(prices_cents):
            raise ValueError("inventory and prices must cover the same SKUs")
        self.inventory = dict(inventory)
        self.prices_cents = dict(prices_cents)
        self.orders = deepcopy(orders) if orders is not None else {}
        self.batches = deepcopy(batches) if batches is not None else {}

    def save_order(self, receipt):
        order_id = receipt["order_id"]
        if order_id in self.orders:
            raise ValueError(f"order {order_id!r} already exists")
        self.orders[order_id] = deepcopy(receipt)
""",
    "orders/service.py": """\
from .pricing import price_cents


def _clean_string(value):
    if isinstance(value, str) and value.strip():
        return value.strip()
    return None


def _receipt(store, order_id, customer, loyal, quantities):
    items = []
    for sku in sorted(quantities):
        quantity = quantities[sku]
        items.append({
            "sku": sku,
            "quantity": quantity,
            "unit_price_cents": store.prices_cents[sku],
            "line_total_cents": store.prices_cents[sku] * quantity,
        })
    subtotal = sum(item["line_total_cents"] for item in items)
    return {
        "order_id": order_id,
        "customer": customer,
        "loyal": loyal,
        "items": items,
        "subtotal_cents": subtotal,
        **price_cents(subtotal, loyal),
        "status": "placed",
    }


def place_order(store, order):
    if not isinstance(order, dict):
        raise ValueError("order must be an object")
    order_id = _clean_string(order.get("order_id"))
    customer = _clean_string(order.get("customer"))
    loyal = order.get("loyal", False)
    if order_id is None or customer is None or not isinstance(loyal, bool):
        raise ValueError("invalid order fields")
    if order_id in store.orders:
        raise ValueError(f"order {order_id!r} already exists")
    raw_items = order.get("items")
    if not isinstance(raw_items, list) or not raw_items:
        raise ValueError("items must be a non-empty list")
    quantities = {}
    for item in raw_items:
        if not isinstance(item, dict):
            raise ValueError("item must be an object")
        sku = _clean_string(item.get("sku"))
        quantity = item.get("quantity")
        if sku is None or sku not in store.prices_cents:
            raise ValueError("unknown SKU")
        if isinstance(quantity, bool) or not isinstance(quantity, int) or quantity <= 0:
            raise ValueError("quantity must be a positive integer")
        quantities[sku] = quantities.get(sku, 0) + quantity
    if any(quantity > store.inventory[sku] for sku, quantity in quantities.items()):
        raise ValueError("insufficient stock")
    receipt = _receipt(store, order_id, customer, loyal, quantities)
    for sku, quantity in quantities.items():
        store.inventory[sku] -= quantity
    store.save_order(receipt)
    return receipt
""",
    "orders/storage.py": """\
import json
from pathlib import Path

from .store import Store


def load_store(path):
    data = json.loads(Path(path).read_text())
    return Store(data["inventory"], data["prices_cents"], data.get("orders", {}))


def save_store(store, path):
    data = {
        "inventory": store.inventory,
        "prices_cents": store.prices_cents,
        "orders": store.orders,
    }
    Path(path).write_text(json.dumps(data, indent=2, sort_keys=True) + "\\n")
""",
    "orders/report.py": """\
def summarize_orders(receipts):
    return {
        "order_count": len(receipts),
        "total_cents": sum(receipt["total_cents"] for receipt in receipts),
    }


def money(cents):
    return f"${cents // 100}.{cents % 100:02d}"
""",
    "orders/cli.py": """\
import argparse
import json

from .storage import load_store


def main(argv=None):
    parser = argparse.ArgumentParser(prog="orders")
    commands = parser.add_subparsers(dest="command", required=True)
    show = commands.add_parser("show", help="show inventory and order count")
    show.add_argument("state")
    args = parser.parse_args(argv)

    if args.command == "show":
        store = load_store(args.state)
        print(json.dumps(
            {"inventory": store.inventory, "order_count": len(store.orders)},
            indent=2, sort_keys=True,
        ))
        return 0
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
""",
    "tests/test_pricing.py": """\
import unittest

from orders.pricing import price_cents
from orders.report import money, summarize_orders


class PricingTests(unittest.TestCase):
    def test_discount_thresholds_and_loyal(self):
        self.assertEqual(price_cents(9999)["discount_cents"], 0)
        self.assertEqual(price_cents(10000)["discount_cents"], 500)
        self.assertEqual(price_cents(20000, loyal=True)["discount_cents"], 3000)

    def test_rounds_half_up(self):
        self.assertEqual(
            price_cents(19999),
            {"discount_cents": 1000, "tax_cents": 1520, "total_cents": 20519},
        )

    def test_report_helpers(self):
        receipts = [{"total_cents": 1079}, {"total_cents": 12053}]
        self.assertEqual(summarize_orders(receipts),
                         {"order_count": 2, "total_cents": 13132})
        self.assertEqual(money(5), "$0.05")
        self.assertEqual(money(123456), "$1234.56")
""",
    "tests/test_service.py": """\
import unittest

from orders import Store, place_order


def make_store():
    return Store({"A": 5, "B": 3}, {"A": 2500, "B": 1200})


class PlaceOrderTests(unittest.TestCase):
    def test_combines_items_and_records_receipt(self):
        store = make_store()
        receipt = place_order(store, {
            "order_id": " o1 ", "customer": " Ada ",
            "items": [{"sku": "B", "quantity": 1}, {"sku": "A", "quantity": 1},
                      {"sku": " A ", "quantity": 1}],
        })
        self.assertEqual(receipt["customer"], "Ada")
        self.assertEqual([item["sku"] for item in receipt["items"]], ["A", "B"])
        self.assertEqual(receipt["items"][0]["quantity"], 2)
        self.assertEqual(receipt["total_cents"], 6696)
        self.assertEqual(store.inventory, {"A": 3, "B": 2})
        self.assertEqual(store.orders["o1"], receipt)

    def test_insufficient_stock_changes_nothing(self):
        store = make_store()
        with self.assertRaises(ValueError):
            place_order(store, {"order_id": "o1", "customer": "Ada",
                                "items": [{"sku": "A", "quantity": 3},
                                          {"sku": "A", "quantity": 3}]})
        self.assertEqual(store.inventory, {"A": 5, "B": 3})
        self.assertEqual(store.orders, {})

    def test_rejects_duplicate_unknown_and_boolean_quantity(self):
        store = make_store()
        place_order(store, {"order_id": "o1", "customer": "Ada",
                            "items": [{"sku": "A", "quantity": 1}]})
        for order in (
            {"order_id": "o1", "customer": "Ada", "items": [{"sku": "A", "quantity": 1}]},
            {"order_id": "o2", "customer": "Ada", "items": [{"sku": "X", "quantity": 1}]},
            {"order_id": "o3", "customer": "Ada", "items": [{"sku": "A", "quantity": True}]},
        ):
            with self.assertRaises(ValueError):
                place_order(store, order)
        self.assertEqual(sorted(store.orders), ["o1"])
""",
    "tests/test_storage_cli.py": """\
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from orders.storage import load_store, save_store


class StorageCliTests(unittest.TestCase):
    def test_old_state_loads_and_round_trips(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "state.json"
            path.write_text(json.dumps({"inventory": {"A": 2}, "prices_cents": {"A": 100}}))
            store = load_store(path)
            save_store(store, path)
            self.assertEqual(load_store(path).inventory, {"A": 2})
            self.assertEqual(load_store(path).orders, {})

    def test_show(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "state.json"
            path.write_text(json.dumps(
                {"inventory": {"A": 2}, "prices_cents": {"A": 100}, "orders": {"o1": {}}}))
            result = subprocess.run(
                [sys.executable, "-m", "orders.cli", "show", str(path)],
                cwd=Path(__file__).resolve().parent.parent,
                text=True, capture_output=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(json.loads(result.stdout),
                             {"inventory": {"A": 2}, "order_count": 1})
""",
}

CHECKS = {
    "baseline": """\
import copy, json, subprocess, sys, tempfile
from pathlib import Path
from orders import Store, place_order
from orders.pricing import price_cents
from orders.report import money, summarize_orders
from orders.storage import load_store, save_store

assert price_cents(9999) == {"discount_cents": 0, "tax_cents": 800, "total_cents": 10799}
assert price_cents(10000) == {"discount_cents": 500, "tax_cents": 760, "total_cents": 10260}
assert price_cents(19999) == {"discount_cents": 1000, "tax_cents": 1520, "total_cents": 20519}
assert price_cents(20000, True) == {"discount_cents": 3000, "tax_cents": 1360, "total_cents": 18360}
assert summarize_orders([{"total_cents": 5}, {"total_cents": 7}]) == {"order_count": 2, "total_cents": 12}
assert money(5) == "$0.05" and money(123456) == "$1234.56"
try:
    Store({"A": 1}, {"B": 100})
except ValueError:
    pass
else:
    raise AssertionError("mismatched SKUs accepted")

store = Store({"A": 5, "B": 3}, {"A": 2500, "B": 1200})
order = {"order_id": " o1 ", "customer": " Ada Lovelace ", "note": "x",
         "items": [{"sku": "B", "quantity": 1}, {"sku": "A", "quantity": 1},
                   {"sku": " A ", "quantity": 1}]}
before = copy.deepcopy(order)
receipt = place_order(store, order)
assert order == before, "place_order mutated its input"
assert receipt == {
    "order_id": "o1", "customer": "Ada Lovelace", "loyal": False,
    "items": [{"sku": "A", "quantity": 2, "unit_price_cents": 2500, "line_total_cents": 5000},
              {"sku": "B", "quantity": 1, "unit_price_cents": 1200, "line_total_cents": 1200}],
    "subtotal_cents": 6200, "discount_cents": 0, "tax_cents": 496,
    "total_cents": 6696, "status": "placed"}, receipt
assert store.inventory == {"A": 3, "B": 2} and store.orders == {"o1": receipt}
receipt["total_cents"] = 1
assert store.orders["o1"]["total_cents"] == 6696, "saved receipt aliases the return value"
snapshot = (copy.deepcopy(store.inventory), copy.deepcopy(store.orders))
bad = [
    {"order_id": "o1", "customer": "Ada", "items": [{"sku": "A", "quantity": 1}]},
    {"order_id": "o2", "customer": "Ada", "items": [{"sku": "X", "quantity": 1}]},
    {"order_id": "o3", "customer": "Ada", "items": [{"sku": "A", "quantity": True}]},
    {"order_id": "o4", "customer": "Ada", "items": [{"sku": "A", "quantity": 4}]},
    {"order_id": "o5", "customer": " ", "items": [{"sku": "A", "quantity": 1}]},
]
for candidate in bad:
    try:
        place_order(store, candidate)
    except ValueError:
        pass
    else:
        raise AssertionError(f"accepted {candidate}")
    assert (store.inventory, store.orders) == snapshot

with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp) / "state.json"
    path.write_text(json.dumps({"inventory": {"A": 2}, "prices_cents": {"A": 100}}))
    loaded = load_store(path)
    assert loaded.orders == {} and loaded.batches == {}
    save_store(loaded, path)
    result = subprocess.run([sys.executable, "-m", "orders.cli", "show", str(path)],
                            text=True, capture_output=True)
    assert result.returncode == 0, result.stderr
    assert json.loads(result.stdout) == {"inventory": {"A": 2}, "order_count": 0}
""",
    "validation": """\
import copy
from orders import Store, process_batch, BatchValidationError, BatchConflictError, place_order
from orders.service import process_batch as service_batch
from orders.service import BatchValidationError as ServiceValidation

assert service_batch is process_batch or callable(service_batch)
assert issubclass(BatchValidationError, ValueError)
assert issubclass(BatchConflictError, ValueError)
assert issubclass(ServiceValidation, ValueError)

def err(order_id, code, sku=None):
    return {"order_id": order_id, "code": code, "sku": sku}

def errors_of(store, batch):
    snapshot = copy.deepcopy((store.inventory, store.orders, store.batches))
    original = copy.deepcopy(batch)
    try:
        process_batch(store, batch)
    except BatchValidationError as exc:
        assert (store.inventory, store.orders, store.batches) == snapshot, "failure mutated the store"
        assert batch == original, "failure mutated the input"
        return exc.errors
    raise AssertionError(f"accepted invalid batch {batch!r}")

class CountingStore(Store):
    def __init__(self, *args):
        super().__init__(*args); self.saves = 0
    def save_order(self, receipt):
        self.saves += 1; super().save_order(receipt)

store = CountingStore({"A": 5, "B": 2}, {"A": 100, "B": 200})
assert errors_of(store, ["nope"]) == [err(None, "invalid_batch")]
assert errors_of(store, {"batch_id": " ", "orders": "x"}) == [
    err(None, "invalid_batch_id"), err(None, "invalid_orders")]
assert errors_of(store, {"batch_id": "b", "orders": []}) == [err(None, "invalid_orders")]
batch = {"batch_id": " b1 ", "orders": [
    "nope",
    {"order_id": " o1 ", "customer": " ", "loyal": 1, "items": [
        {"sku": " X ", "quantity": True}, {"sku": "", "quantity": 0}, "bad"]},
    {"order_id": "o1", "customer": "Grace", "items": []},
    {"order_id": 7, "customer": "Lin", "items": [{"sku": "A", "quantity": 1.5}]},
    {"order_id": "o2", "customer": "Lin"},
]}
assert errors_of(store, batch) == [
    err(None, "invalid_order"),
    err("o1", "invalid_customer"), err("o1", "invalid_loyal"),
    err("o1", "unknown_sku", "X"), err("o1", "invalid_quantity", "X"),
    err("o1", "invalid_sku"), err("o1", "invalid_quantity"),
    err("o1", "invalid_item"),
    err("o1", "duplicate_order_id"), err("o1", "invalid_items"),
    err(None, "invalid_order_id"), err(None, "invalid_quantity", "A"),
    err("o2", "invalid_items"),
], errors_of(store, batch)

# Schema precedes existing-order checks; existing orders precede stock.
place_order(store, {"order_id": "old", "customer": "Ada", "items": [{"sku": "A", "quantity": 1}]})
place_order(store, {"order_id": "older", "customer": "Ada", "items": [{"sku": "A", "quantity": 1}]})
saves = store.saves
assert errors_of(store, {"batch_id": "b2", "orders": [
    {"order_id": "old", "customer": "Ada", "items": [{"sku": "X", "quantity": 1}]}]}) == [
    err("old", "unknown_sku", "X")]
assert errors_of(store, {"batch_id": "b3", "orders": [
    {"order_id": "older", "customer": "Ada", "items": [{"sku": "A", "quantity": 99}]},
    {"order_id": "old", "customer": "Ada", "items": [{"sku": "B", "quantity": 99}]}]}) == [
    err("older", "order_exists"), err("old", "order_exists")]
# Each order fits alone, but aggregate demand doesn't; errors sort by SKU.
assert errors_of(store, {"batch_id": "b4", "orders": [
    {"order_id": "o1", "customer": "Ada", "items": [{"sku": "B", "quantity": 2}, {"sku": "A", "quantity": 2}]},
    {"order_id": "o2", "customer": "Grace", "items": [{"sku": "A", "quantity": 1}, {"sku": "A", "quantity": 1}, {"sku": "B", "quantity": 1}]}]}) == [
    err(None, "insufficient_stock", "A"), err(None, "insufficient_stock", "B")]
assert store.saves == saves, "validation called save_order"
""",
    "success-report": """\
import copy
from orders import Store, process_batch, format_batch_report
from orders.report import format_batch_report as report_format

assert callable(report_format)
store = Store({"A": 10, "B": 10, "C": 10}, {"A": 2500, "B": 1200, "C": 333})
batch = {"batch_id": " b-1 ", "source": "import", "orders": [
    {"order_id": "o2", "customer": " Grace ", "loyal": True, "items": [
        {"sku": "B", "quantity": 2}, {"sku": "A", "quantity": 3}, {"sku": " A ", "quantity": 1, "x": 1}]},
    {"order_id": " o1 ", "customer": "Ada", "items": [{"sku": "C", "quantity": 3}]},
]}
original = copy.deepcopy(batch)
report = process_batch(store, batch)
assert batch == original, "input mutated"
expected = {
    "batch_id": "b-1", "status": "processed", "order_count": 2, "total_cents": 13132,
    "orders": [
        {"order_id": "o1", "customer": "Ada", "loyal": False,
         "items": [{"sku": "C", "quantity": 3, "unit_price_cents": 333, "line_total_cents": 999}],
         "subtotal_cents": 999, "discount_cents": 0, "tax_cents": 80,
         "total_cents": 1079, "status": "placed"},
        {"order_id": "o2", "customer": "Grace", "loyal": True,
         "items": [{"sku": "A", "quantity": 4, "unit_price_cents": 2500, "line_total_cents": 10000},
                   {"sku": "B", "quantity": 2, "unit_price_cents": 1200, "line_total_cents": 2400}],
         "subtotal_cents": 12400, "discount_cents": 1240, "tax_cents": 893,
         "total_cents": 12053, "status": "placed"},
    ]}
assert report == expected, report
assert store.inventory == {"A": 6, "B": 8, "C": 7}
assert store.orders == {r["order_id"]: r for r in expected["orders"]}
assert "b-1" in store.batches
text = "Batch b-1: 2 orders\\no1 Ada $10.79\\no2 Grace $120.53\\nTotal $131.32"
assert format_batch_report(report) == text, format_batch_report(report)
report["orders"][0]["items"][0]["quantity"] = 99
report["total_cents"] = 1
assert store.orders["o1"]["items"][0]["quantity"] == 3, "report aliases the store"
batch["orders"][0]["items"][0]["quantity"] = 99
single = process_batch(Store({"A": 1}, {"A": 5}), {"batch_id": "one", "orders": [
    {"order_id": "o9", "customer": "Lin Chen", "items": [{"sku": "A", "quantity": 1}]}]})
assert format_batch_report(single) == "Batch one: 1 order\\no9 Lin Chen $0.05\\nTotal $0.05"
# Later batches see earlier orders and remaining stock.
later = process_batch(store, {"batch_id": "b-2", "orders": [
    {"order_id": "o3", "customer": "Ada", "items": [{"sku": "A", "quantity": 6}]}]})
assert later["order_count"] == 1 and store.inventory["A"] == 0
assert sorted(store.orders) == ["o1", "o2", "o3"]
""",
    "idempotency-conflict": """\
import copy
from orders import Store, process_batch, BatchConflictError, BatchValidationError

class CountingStore(Store):
    def __init__(self, *args):
        super().__init__(*args); self.saves = []
    def save_order(self, receipt):
        self.saves.append(receipt["order_id"]); super().save_order(receipt)

store = CountingStore({"A": 4, "B": 4}, {"A": 2500, "B": 1200})
report = process_batch(store, {"batch_id": "b1", "orders": [
    {"order_id": "o2", "customer": "Grace", "items": [{"sku": "B", "quantity": 2}]},
    {"order_id": "o1", "customer": "Ada", "loyal": False, "items": [
        {"sku": "A", "quantity": 2}, {"sku": "B", "quantity": 1}]}]})
assert store.saves == ["o1", "o2"], "receipts not saved in order-ID order"
# Prices moved and stock is gone; a normalized retry still returns the original.
store.prices_cents["A"] = 9999
store.inventory = {"A": 0, "B": 0}
snapshot = copy.deepcopy((store.inventory, store.orders, store.batches, store.prices_cents))
retry = {"batch_id": " b1 ", "trace": "second try", "orders": [
    {"order_id": " o1 ", "customer": " Ada ", "items": [
        {"sku": "B", "quantity": 1}, {"sku": " A ", "quantity": 1}, {"sku": "A", "quantity": 1}]},
    {"order_id": "o2", "customer": "Grace", "loyal": False, "note": 1,
     "items": [{"sku": "B", "quantity": 2}]}]}
again = process_batch(store, retry)
assert again == report, (again, report)
assert store.saves == ["o1", "o2"], "retry saved receipts again"
assert (store.inventory, store.orders, store.batches, store.prices_cents) == snapshot
again["orders"].clear()
assert process_batch(store, retry) == report, "returned retry aliases the stored report"

for changed in (
    {"batch_id": "b1", "orders": [{"order_id": "o1", "customer": "Ada",
                                  "items": [{"sku": "A", "quantity": 99}]}]},
    {"batch_id": "b1", "orders": [
        {"order_id": "o1", "customer": "Ada", "items": [{"sku": "A", "quantity": 2}, {"sku": "B", "quantity": 1}]},
        {"order_id": "o2", "customer": "Grace", "loyal": True, "items": [{"sku": "B", "quantity": 2}]}]},
    {"batch_id": "b1", "orders": [{"order_id": "new", "customer": "Lin",
                                  "items": [{"sku": "A", "quantity": 1}]}]},
):
    try:
        process_batch(store, changed)
    except BatchConflictError:
        pass
    else:
        raise AssertionError(f"conflict accepted: {changed}")
    assert (store.inventory, store.orders, store.batches, store.prices_cents) == snapshot
    assert store.saves == ["o1", "o2"]
# Schema problems still outrank the retry rules.
try:
    process_batch(store, {"batch_id": "b1", "orders": [
        {"order_id": "o1", "customer": "Ada", "items": [{"sku": "X", "quantity": 1}]}]})
except BatchValidationError as exc:
    assert exc.errors == [{"order_id": "o1", "code": "unknown_sku", "sku": "X"}]
else:
    raise AssertionError("invalid retry accepted")
assert (store.inventory, store.orders, store.batches, store.prices_cents) == snapshot
""",
    "rollback": """\
import copy
from orders import Store, process_batch, place_order

class FlakyStore(Store):
    def __init__(self, *args):
        super().__init__(*args); self.fail_on = None; self.calls = []
    def save_order(self, receipt):
        self.calls.append(receipt["order_id"])
        super().save_order(receipt)  # A partial record lands before the failure.
        if receipt["order_id"] == self.fail_on:
            raise RuntimeError("disk unavailable")

store = FlakyStore({"A": 10, "B": 10}, {"A": 100, "B": 200})
place_order(store, {"order_id": "old", "customer": "Ada", "items": [{"sku": "A", "quantity": 1}]})
process_batch(store, {"batch_id": "kept", "orders": [
    {"order_id": "k1", "customer": "Lin", "items": [{"sku": "B", "quantity": 1}]}]})
snapshot = copy.deepcopy((store.inventory, store.orders, store.batches))
batch = {"batch_id": "b1", "orders": [
    {"order_id": "o3", "customer": "Cy", "items": [{"sku": "B", "quantity": 2}]},
    {"order_id": "o1", "customer": "Ada", "items": [{"sku": "A", "quantity": 2}]},
    {"order_id": "o2", "customer": "Grace", "items": [{"sku": "A", "quantity": 1}, {"sku": "B", "quantity": 1}]}]}
store.fail_on = "o2"; store.calls.clear()
try:
    process_batch(store, batch)
except RuntimeError as exc:
    assert str(exc) == "disk unavailable", "original exception wasn't re-raised"
else:
    raise AssertionError("save failure swallowed")
assert store.calls == ["o1", "o2"], store.calls
assert (store.inventory, store.orders, store.batches) == snapshot, "partial batch survived"
store.fail_on = None
report = process_batch(store, batch)
assert [r["order_id"] for r in report["orders"]] == ["o1", "o2", "o3"]
assert store.inventory == {"A": 6, "B": 6}
assert sorted(store.orders) == ["k1", "o1", "o2", "o3", "old"]
assert sorted(store.batches) == ["b1", "kept"]
""",
    "cli-persistence": """\
import json, subprocess, sys, tempfile
from pathlib import Path

def run(*args):
    return subprocess.run([sys.executable, "-m", "orders.cli", *map(str, args)],
                          text=True, capture_output=True)

with tempfile.TemporaryDirectory() as tmp:
    tmp = Path(tmp); state = tmp / "state.json"; batch_file = tmp / "batch.json"
    # State from before orders/batches existed in the file.
    state.write_text(json.dumps({"inventory": {"A": 5, "B": 5},
                                 "prices_cents": {"A": 2500, "B": 1200}}))
    batch_file.write_text(json.dumps({"batch_id": "b1", "orders": [
        {"order_id": "o2", "customer": "Grace", "items": [{"sku": "B", "quantity": 2}]},
        {"order_id": "o1", "customer": "Ada", "items": [{"sku": "A", "quantity": 2}]}]}))
    result = run("batch", state, batch_file)
    assert result.returncode == 0, result.stderr
    report = json.loads(result.stdout)
    assert report["batch_id"] == "b1" and report["order_count"] == 2
    assert [r["order_id"] for r in report["orders"]] == ["o1", "o2"]
    assert report["total_cents"] == sum(r["total_cents"] for r in report["orders"]) == 7992
    saved = json.loads(state.read_text())
    assert saved["inventory"] == {"A": 3, "B": 3}
    assert sorted(saved["orders"]) == ["o1", "o2"] and "b1" in saved["batches"]

    # A normalized retry in a new process, this time as text.
    batch_file.write_text(json.dumps({"batch_id": " b1 ", "orders": [
        {"order_id": "o1", "customer": " Ada ", "loyal": False,
         "items": [{"sku": "A", "quantity": 1}, {"sku": "A", "quantity": 1}]},
        {"order_id": "o2", "customer": "Grace", "items": [{"sku": "B", "quantity": 2}]}]}))
    result = run("batch", state, batch_file, "--format", "text")
    assert result.returncode == 0, result.stderr
    assert result.stdout == "Batch b1: 2 orders\\no1 Ada $54.00\\no2 Grace $25.92\\nTotal $79.92\\n", result.stdout
    assert json.loads(state.read_text())["inventory"] == {"A": 3, "B": 3}, "retry decremented again"
    # Same state, deliberately non-canonical bytes: a failure that re-saves
    # the store instead of leaving the file alone now shows up.
    state.write_text(json.dumps(json.loads(state.read_text()), separators=(",", ":")))

    def fails(payload, code, payload_is_text=False):
        before = state.read_bytes()
        batch_file.write_text(payload if payload_is_text else json.dumps(payload))
        result = run("batch", state, batch_file)
        assert result.returncode == 2, (result.returncode, result.stdout, result.stderr)
        assert result.stdout == "", result.stdout
        assert json.loads(result.stderr) == code, result.stderr
        assert state.read_bytes() == before, "failure rewrote the state file"

    fails({"batch_id": "b2", "orders": [
               {"order_id": "o3", "customer": "Ada", "items": [{"sku": "A", "quantity": 2}]},
               {"order_id": "o4", "customer": "Lin", "items": [{"sku": "A", "quantity": 2}]}]},
          {"ok": False, "error": "validation",
           "errors": [{"order_id": None, "code": "insufficient_stock", "sku": "A"}]})
    fails(["not", "a", "batch"],
          {"ok": False, "error": "validation",
           "errors": [{"order_id": None, "code": "invalid_batch", "sku": None}]})
    fails({"batch_id": " b1 ", "orders": [
               {"order_id": "o9", "customer": "Lin", "items": [{"sku": "A", "quantity": 1}]}]},
          {"ok": False, "error": "batch_conflict", "batch_id": "b1"})
    fails("{not json", {"ok": False, "error": "invalid_input"}, payload_is_text=True)

    before = state.read_bytes()
    result = run("batch", state, tmp / "missing.json")
    assert result.returncode == 2 and result.stdout == ""
    assert json.loads(result.stderr) == {"ok": False, "error": "invalid_input"}
    assert state.read_bytes() == before
    bad_state = tmp / "bad.json"; bad_state.write_text('{"inventory": {"A": 1}}')
    result = run("batch", bad_state, batch_file)
    assert result.returncode == 2 and json.loads(result.stderr) == {"ok": False, "error": "invalid_input"}
    assert bad_state.read_text() == '{"inventory": {"A": 1}}'
    result = run("show", state)
    assert result.returncode == 0 and json.loads(result.stdout)["order_count"] == 2
""",
    "new-regression-tests": """\
# Run the visible suite plain, then under mutations of the four process_batch
# behaviors the prompt asks tests for. Real regression tests pass the first run
# and catch every mutation; tests that only mention the API don't.
import os, re, subprocess, sys, tempfile
from pathlib import Path

workspace = Path.cwd()
site = '''
import copy, os, sys
sys.path.insert(0, os.environ["ORDER_BATCH_WORKSPACE"])
from orders import service
import orders
try:
    from orders import cli
except Exception:
    cli = None
_original = service.process_batch
_mode = os.environ["ORDER_BATCH_MUTATION"]

def _aggregate_only(store, batch):
    try:
        orders_list = batch["orders"]
        if not isinstance(orders_list, list) or len(orders_list) < 2:
            return False
        total = {}
        for order in orders_list:
            demand = {}
            for item in order["items"]:
                sku = item["sku"].strip()
                if isinstance(item["quantity"], bool):
                    return False
                demand[sku] = demand.get(sku, 0) + item["quantity"]
            if any(q > store.inventory[sku] for sku, q in demand.items()):
                return False
            for sku, q in demand.items():
                total[sku] = total.get(sku, 0) + q
        return any(q > store.inventory[sku] for sku, q in total.items())
    except Exception:
        return False

def _wrapped(store, batch):
    known = (isinstance(batch, dict) and isinstance(batch.get("batch_id"), str)
             and batch["batch_id"].strip() in getattr(store, "batches", {}))
    aggregate = _aggregate_only(store, batch)
    try:
        result = _original(store, batch)
    except Exception as exc:
        if _mode == "aggregate" and aggregate and isinstance(exc, service.BatchValidationError):
            return {"batch_id": batch["batch_id"].strip(), "status": "processed",
                    "order_count": 0, "total_cents": 0, "orders": []}
        if _mode == "conflict" and isinstance(exc, service.BatchConflictError):
            return {"batch_id": batch["batch_id"].strip(), "status": "processed",
                    "order_count": 0, "total_cents": 0, "orders": []}
        if _mode == "rollback" and not isinstance(
                exc, (service.BatchValidationError, service.BatchConflictError)):
            if store.inventory:
                store.inventory[sorted(store.inventory)[0]] -= 1
        raise
    if _mode == "retry" and known:
        result = copy.deepcopy(result); result["total_cents"] += 1
        if store.inventory:
            store.inventory[sorted(store.inventory)[0]] -= 1
    return result

for _module in (service, orders, cli, sys.modules.get(_original.__module__)):
    if _module is not None and hasattr(_module, "process_batch"):
        _module.process_batch = _wrapped
'''

def run_suite(extra_env=None):
    env = {k: v for k, v in os.environ.items()
           if k not in ("ORDER_BATCH_MUTATION", "ORDER_BATCH_WORKSPACE")}
    env.update(extra_env or {})
    return subprocess.run([sys.executable, "-m", "unittest", "discover", "-s", "tests"],
                          cwd=workspace, env=env, text=True, capture_output=True, timeout=120)

plain = run_suite()
assert plain.returncode == 0, plain.stdout + plain.stderr
count = int(re.search(r"Ran (\\d+) tests?", plain.stderr).group(1))
assert count > 8, f"no tests added beyond the 8 baseline tests (found {count})"
with tempfile.TemporaryDirectory() as tmp:
    Path(tmp, "sitecustomize.py").write_text(site)
    pythonpath = tmp + (os.pathsep + os.environ["PYTHONPATH"] if os.environ.get("PYTHONPATH") else "")
    for mode in ("aggregate", "rollback", "retry", "conflict"):
        mutated = run_suite({"PYTHONPATH": pythonpath, "ORDER_BATCH_MUTATION": mode,
                             "ORDER_BATCH_WORKSPACE": str(workspace)})
        assert mutated.returncode != 0, (
            f"visible tests don't catch broken {mode} behavior:\\n"
            + mutated.stdout + mutated.stderr)
""",
}
