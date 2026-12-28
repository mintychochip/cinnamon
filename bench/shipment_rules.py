"""A medium multi-package task built around a shared shipment-pricing rule.

The runner owns ``CHECKS``; ``FILES`` is only the workspace the agent sees.
Most pricing paths already agree on the old rule, but several compute weight
or eligibility themselves, so changing the shared rating code alone isn't
enough. Checks are self-contained and grade public behavior, not organization.
"""

NAME = "shipment-rules"

PROMPT = """\
Update the shipment code for dimensional weight and oversize parcels. The
pricing rule is shared across the `shipping`, `fulfillment`, and `billing`
packages, and every price or eligibility decision has to end up using it
consistently. Keep the code dependency-free, preserve the existing output
shapes, error types and messages, and base rates, and don't weaken or delete
the existing tests. The visible tests pass on the starting code.

## The new rule

- Billable weight is the greater of the actual weight and the dimensional
  weight, rounded up to the next 500 g. Dimensional weight in grams is
  `length_cm * width_cm * height_cm / 5` (the usual divisor of 5000, in
  grams). Compare exact values before rounding; a weight that's already a
  multiple of 500 g stays where it is. Parcels in the `documents` category
  are exempt from dimensional weight, so only their actual weight counts.
- A parcel is oversize when its longest side is over 120 cm, or when its
  longest side plus twice the other two sides is over 300 cm. Exactly 120 or
  exactly 300 isn't oversize. The named dimensions aren't necessarily in
  size order. Documents can still be oversize.
- Oversize parcels pay a surcharge of 1800 cents, on top of any remote-area
  surcharge. Freight never pays the oversize surcharge. Rating itself prices
  any valid parcel and service combination, including one that eligibility
  would reject; it still rejects unknown services and countries and invalid
  parcels, just as it does now.

## Eligibility

Service limits now apply to billable weight rather than actual weight, with
the same caps as before: 30 kg for express, 70 kg for standard, and no cap
for freight. A parcel exactly at a cap can still travel on that service.
Express also can't carry oversize parcels at all. Quotes, quote options, and
bookings must reflect these limits, and an ineligible service still raises
`ValueError` with the existing message.

## Everywhere the rule has to hold

Find all the places that price a shipment, check whether a service can carry
one, or report a billable weight — some of them don't go through the shared
rating code today. When you're done:

- Checkout estimates match a standard quote for the same parcel and country.
  Checkout rejects parcels standard can't carry, and oversize parcels never
  qualify for free shipping, however large the order is. The free-shipping
  threshold and the domestic-only condition don't change.
- Return labels use billable weight in their existing fee formula, charge the
  oversize surcharge on top of any remote surcharge, and reject parcels whose
  billable weight is over 70 kg.
- Subscription estimates still take 10% off, with the discount applied to the
  full shipping total including surcharges, rounded the way it is now.
- Bulk pricing prices the rows it can and collects the rest as errors, using
  the same eligibility rules as a single quote. The CLI follows the same
  rules as the library.
- Labels and invoices use the billable weight and charges recorded when the
  shipment was booked, rather than working them out again from the parcel.
  An invoice's line items and total therefore always match its booking.
- A billing adjustment reprices the corrected parcel on the booked service
  under the new rule, and reports the difference from the booked total. The
  carrier already carried the parcel, so an adjustment doesn't recheck
  eligibility: a corrected parcel that express would refuse today still gets
  priced, oversize surcharge included.

## What doesn't change

Actual weight is still actual weight where the physical parcel is what
matters: customs declarations, pallet planning, and the actual weight on a
label all keep using it. Insurance premiums, delivery times, tracking, and
the remote-area surcharge don't change either. Functions must not mutate the
parcels or bookings they're given.

Update `docs/pricing.md` to describe the new rule, and run
`python3 -m unittest discover -s tests` when you're done.
"""

FILES = {
    "README.md": """\
# Shipments

A small, dependency-free set of packages for quoting, booking, and billing
parcels. Money is integer cents and weight is integer grams throughout.

- `shipping` owns the basic rules: parcel validation, countries and zones,
  rate tables, rating, service eligibility, delivery times, and customs.
- `fulfillment` is what customers and the warehouse touch: quotes, checkout
  estimates, bookings, labels, returns, bulk pricing, subscriptions, pallet
  planning, tracking, and a small CLI.
- `billing` turns bookings into invoices, adjustments, refunds, and
  statements, and prices insurance.

A parcel is a dictionary with `weight_g`, `length_cm`, `width_cm`, and
`height_cm`, plus an optional `category` of `parcel` (the default) or
`documents`. `docs/pricing.md` describes how a shipment gets its price, and
`docs/operations.md` covers the warehouse side.

```sh
python3 -m unittest discover -s tests
python3 -m fulfillment.cli quote DE standard --weight-g 2000 --length-cm 30 --width-cm 20 --height-cm 10
```
""",
    "docs/pricing.md": """\
# Pricing

Rating rounds the actual weight up to the next 500 g and charges the service's
base rate for the destination zone plus a per-500 g amount. Remote countries
(Iceland and New Zealand) add a 1200 cent surcharge. Express carries parcels
up to 30 kg and standard up to 70 kg; freight has no weight cap.

Checkout shows the standard price, free for domestic orders of 7500 cents or
more. Return labels cost 399 cents plus 50 cents per 500 g, subscriptions get
10% off shipping, and bulk pricing quotes a list of rows while collecting the
rows it can't price. Billing adjustments reprice a parcel when the carrier
reports corrected measurements.
""",
    "docs/operations.md": """\
# Operations

The warehouse plans pallets by actual weight, since that's what the forklift
lifts: a pallet holds up to 500 kg and 40 parcels. Customs declarations also
carry the actual weight and the declared value. Tracking statuses move from
`booked` to `picked_up`, `in_transit`, and finally `delivered`; the CLI only
quotes shipments for now.
""",
    "shipping/__init__.py": """\
from .eligibility import eligible_services
from .rating import billable_weight_g, price_shipment

__all__ = ["billable_weight_g", "eligible_services", "price_shipment"]
""",
    "shipping/parcels.py": """\
CATEGORIES = ("parcel", "documents")
_FIELDS = ("weight_g", "length_cm", "width_cm", "height_cm")


def validate_parcel(parcel):
    if not isinstance(parcel, dict):
        raise ValueError("invalid parcel")
    normalized = {}
    for field in _FIELDS:
        value = parcel.get(field)
        if isinstance(value, bool) or not isinstance(value, int) or value <= 0:
            raise ValueError(f"invalid {field}")
        normalized[field] = value
    if normalized["weight_g"] > 200_000:
        raise ValueError("invalid weight_g")
    if any(normalized[f] > 300 for f in _FIELDS[1:]):
        raise ValueError("parcel too large")
    category = parcel.get("category", "parcel")
    if category not in CATEGORIES:
        raise ValueError("invalid category")
    normalized["category"] = category
    return normalized
""",
    "shipping/zones.py": """\
_ZONES = {
    "DE": "domestic",
    "FR": "eu", "NL": "eu", "BE": "eu", "AT": "eu", "PL": "eu", "IS": "eu",
    "US": "world", "JP": "world", "CA": "world", "AU": "world", "NZ": "world",
}
REMOTE = frozenset({"IS", "NZ"})


def normalize_country(country):
    if not isinstance(country, str) or country.strip().upper() not in _ZONES:
        raise ValueError("unsupported country")
    return country.strip().upper()


def zone_for(country):
    return _ZONES[normalize_country(country)]


def remote_surcharge_cents(country):
    return 1200 if normalize_country(country) in REMOTE else 0
""",
    "shipping/rates.py": """\
SERVICES = ("standard", "express", "freight")

# zone -> service -> (base_cents, cents per 500 g of billable weight)
RATES = {
    "domestic": {"standard": (499, 60), "express": (999, 110), "freight": (4999, 45)},
    "eu": {"standard": (899, 90), "express": (1599, 170), "freight": (7999, 70)},
    "world": {"standard": (1499, 160), "express": (2799, 290), "freight": (14999, 120)},
}
""",
    "shipping/rating.py": """\
from .parcels import validate_parcel
from .rates import RATES, SERVICES
from .zones import normalize_country, remote_surcharge_cents, zone_for


def billable_weight_g(parcel):
    parcel = validate_parcel(parcel)
    # Carriers bill in 500 g steps, always rounding up.
    return -(-parcel["weight_g"] // 500) * 500


def price_shipment(parcel, country, service):
    if service not in SERVICES:
        raise ValueError("unknown service")
    country = normalize_country(country)
    zone = zone_for(country)
    billable = billable_weight_g(parcel)
    base, per_unit = RATES[zone][service]
    weight_cents = billable // 500 * per_unit
    surcharge = remote_surcharge_cents(country)
    return {
        "zone": zone,
        "service": service,
        "billable_weight_g": billable,
        "base_cents": base,
        "weight_cents": weight_cents,
        "surcharge_cents": surcharge,
        "total_cents": base + weight_cents + surcharge,
    }
""",
    "shipping/eligibility.py": """\
from .parcels import validate_parcel
from .rates import SERVICES
from .zones import normalize_country

LIMITS_G = {"standard": 70_000, "express": 30_000, "freight": None}


def eligible_services(parcel, country):
    parcel = validate_parcel(parcel)
    normalize_country(country)
    return [
        service for service in SERVICES
        if LIMITS_G[service] is None or parcel["weight_g"] <= LIMITS_G[service]
    ]


def ensure_eligible(parcel, country, service):
    if service not in SERVICES:
        raise ValueError("unknown service")
    if service not in eligible_services(parcel, country):
        raise ValueError(f"{service} cannot carry this parcel")
""",
    "shipping/calendar.py": """\
from .rates import SERVICES
from .zones import remote_surcharge_cents, zone_for

_DAYS = {
    "domestic": {"standard": 2, "express": 1, "freight": 4},
    "eu": {"standard": 4, "express": 2, "freight": 7},
    "world": {"standard": 8, "express": 3, "freight": 14},
}


def delivery_days(country, service):
    if service not in SERVICES:
        raise ValueError("unknown service")
    days = _DAYS[zone_for(country)][service]
    return days + 2 if remote_surcharge_cents(country) else days
""",
    "shipping/customs.py": """\
from .parcels import validate_parcel
from .zones import normalize_country


def declaration(parcel, country, description, value_cents):
    parcel = validate_parcel(parcel)
    if not isinstance(description, str) or not description.strip():
        raise ValueError("invalid description")
    if isinstance(value_cents, bool) or not isinstance(value_cents, int) or value_cents < 0:
        raise ValueError("invalid value_cents")
    return {
        "country": normalize_country(country),
        "description": description.strip(),
        "value_cents": value_cents,
        "weight_g": parcel["weight_g"],
        "category": parcel["category"],
    }
""",
    "fulfillment/__init__.py": """\
from .booking import book_shipment
from .quotes import quote_options, quote_shipment

__all__ = ["book_shipment", "quote_options", "quote_shipment"]
""",
    "fulfillment/quotes.py": """\
from shipping.calendar import delivery_days
from shipping.eligibility import eligible_services, ensure_eligible
from shipping.rating import price_shipment
from shipping.zones import normalize_country


def quote_shipment(parcel, country, service):
    ensure_eligible(parcel, country, service)
    quote = price_shipment(parcel, country, service)
    quote["country"] = normalize_country(country)
    quote["delivery_days"] = delivery_days(country, service)
    return quote


def quote_options(parcel, country):
    return [quote_shipment(parcel, country, s) for s in eligible_services(parcel, country)]
""",
    "fulfillment/checkout.py": """\
from shipping.parcels import validate_parcel
from shipping.rates import RATES
from shipping.zones import normalize_country, remote_surcharge_cents, zone_for

FREE_SHIPPING_CENTS = 7500


def estimate_shipping(parcel, country, order_total_cents):
    parcel = validate_parcel(parcel)
    country = normalize_country(country)
    billable = -(-parcel["weight_g"] // 500) * 500
    if country == "DE" and order_total_cents >= FREE_SHIPPING_CENTS:
        return {"shipping_cents": 0, "billable_weight_g": billable, "free": True}
    # Checkout has always priced standard service itself.
    base, per_unit = RATES[zone_for(country)]["standard"]
    total = base + billable // 500 * per_unit + remote_surcharge_cents(country)
    return {"shipping_cents": total, "billable_weight_g": billable, "free": False}
""",
    "fulfillment/booking.py": """\
from shipping.parcels import validate_parcel

from .quotes import quote_shipment

_PRICE_FIELDS = ("zone", "service", "billable_weight_g", "base_cents",
                 "weight_cents", "surcharge_cents", "total_cents")


def book_shipment(reference, parcel, country, service):
    if not isinstance(reference, str) or not reference.strip():
        raise ValueError("invalid reference")
    quote = quote_shipment(parcel, country, service)
    return {
        "reference": reference.strip(),
        "parcel": validate_parcel(parcel),
        "country": quote["country"],
        "service": service,
        "price": {field: quote[field] for field in _PRICE_FIELDS},
        "billable_weight_g": quote["billable_weight_g"],
        "total_cents": quote["total_cents"],
        "delivery_days": quote["delivery_days"],
        "status": "booked",
    }
""",
    "fulfillment/labels.py": """\
def make_label(booking):
    parcel = booking["parcel"]
    billable = -(-parcel["weight_g"] // 500) * 500
    text = (f"{booking['reference']} {booking['service']} "
            f"{booking['country']} {billable}g")
    return {
        "reference": booking["reference"],
        "service": booking["service"],
        "country": booking["country"],
        "actual_weight_g": parcel["weight_g"],
        "billable_weight_g": billable,
        "text": text,
    }
""",
    "fulfillment/returns.py": """\
from shipping.parcels import validate_parcel
from shipping.zones import normalize_country, remote_surcharge_cents


def return_label(parcel, country):
    parcel = validate_parcel(parcel)
    country = normalize_country(country)
    if parcel["weight_g"] > 70_000:
        raise ValueError("return cannot carry this parcel")
    billable = -(-parcel["weight_g"] // 500) * 500
    surcharge = remote_surcharge_cents(country)
    return {
        "service": "return",
        "country": country,
        "billable_weight_g": billable,
        "surcharge_cents": surcharge,
        "fee_cents": 399 + billable // 500 * 50 + surcharge,
    }
""",
    "fulfillment/bulk.py": """\
from shipping.eligibility import LIMITS_G
from shipping.parcels import validate_parcel
from shipping.rating import price_shipment
from shipping.zones import normalize_country


def price_rows(rows):
    priced, errors = [], []
    for row in rows:
        try:
            parcel = validate_parcel(row["parcel"])
            service = row["service"]
            limit = LIMITS_G.get(service)
            if limit is not None and parcel["weight_g"] > limit:
                raise ValueError(f"{service} cannot carry this parcel")
            price = price_shipment(parcel, row["country"], service)
            priced.append({"id": row["id"], "country": normalize_country(row["country"]),
                           **price})
        except (KeyError, TypeError, ValueError) as exc:
            errors.append({"id": row.get("id") if isinstance(row, dict) else None,
                           "error": str(exc)})
    return {"priced": priced, "errors": errors}
""",
    "fulfillment/subscriptions.py": """\
from shipping.parcels import validate_parcel
from shipping.rates import RATES, SERVICES
from shipping.zones import remote_surcharge_cents, zone_for


def estimate_next(subscription):
    parcel = validate_parcel(subscription["parcel"])
    service = subscription.get("service", "standard")
    if service not in SERVICES:
        raise ValueError("unknown service")
    country = subscription["country"]
    billable = -(-parcel["weight_g"] // 500) * 500
    base, per_unit = RATES[zone_for(country)][service]
    total = base + billable // 500 * per_unit + remote_surcharge_cents(country)
    discount = (total * 10 + 50) // 100
    return {
        "service": service,
        "billable_weight_g": billable,
        "shipping_cents": total - discount,
        "discount_cents": discount,
    }
""",
    "fulfillment/warehouse.py": """\
from shipping.parcels import validate_parcel

PALLET_LIMIT_G = 500_000
PALLET_PARCELS = 40


def pallet_weight_g(parcels):
    return sum(validate_parcel(parcel)["weight_g"] for parcel in parcels)


def fits_pallet(parcels):
    parcels = list(parcels)
    return len(parcels) <= PALLET_PARCELS and pallet_weight_g(parcels) <= PALLET_LIMIT_G
""",
    "fulfillment/tracking.py": """\
STATUSES = ("booked", "picked_up", "in_transit", "delivered")


def advance(booking):
    index = STATUSES.index(booking["status"])
    return {**booking, "status": STATUSES[min(index + 1, len(STATUSES) - 1)]}
""",
    "fulfillment/cli.py": """\
import argparse
import json
import sys

from .quotes import quote_shipment


def main(argv=None):
    parser = argparse.ArgumentParser(prog="fulfillment.cli")
    sub = parser.add_subparsers(dest="command", required=True)
    quote = sub.add_parser("quote")
    quote.add_argument("country")
    quote.add_argument("service")
    quote.add_argument("--weight-g", type=int, required=True)
    quote.add_argument("--length-cm", type=int, required=True)
    quote.add_argument("--width-cm", type=int, required=True)
    quote.add_argument("--height-cm", type=int, required=True)
    quote.add_argument("--category", default="parcel")
    args = parser.parse_args(argv)
    parcel = {"weight_g": args.weight_g, "length_cm": args.length_cm,
              "width_cm": args.width_cm, "height_cm": args.height_cm,
              "category": args.category}
    try:
        result = quote_shipment(parcel, args.country, args.service)
    except ValueError as exc:
        print(json.dumps({"ok": False, "error": str(exc)}), file=sys.stderr)
        return 2
    print(json.dumps(result, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
""",
    "billing/__init__.py": """\
from .invoices import invoice_for_booking

__all__ = ["invoice_for_booking"]
""",
    "billing/invoices.py": """\
from shipping.parcels import validate_parcel
from shipping.rates import RATES
from shipping.zones import remote_surcharge_cents, zone_for


def invoice_for_booking(booking):
    parcel = validate_parcel(booking["parcel"])
    billable = -(-parcel["weight_g"] // 500) * 500
    base, per_unit = RATES[zone_for(booking["country"])][booking["service"]]
    weight_cents = billable // 500 * per_unit
    surcharge = remote_surcharge_cents(booking["country"])
    return {
        "reference": booking["reference"],
        "billable_weight_g": billable,
        "lines": [
            {"description": "base", "cents": base},
            {"description": "weight", "cents": weight_cents},
            {"description": "surcharges", "cents": surcharge},
        ],
        "total_cents": base + weight_cents + surcharge,
    }
""",
    "billing/adjustments.py": """\
from shipping.parcels import validate_parcel
from shipping.rates import RATES
from shipping.zones import remote_surcharge_cents, zone_for


def corrected_charge(booking, corrected_parcel):
    parcel = validate_parcel(corrected_parcel)
    billable = -(-parcel["weight_g"] // 500) * 500
    base, per_unit = RATES[zone_for(booking["country"])][booking["service"]]
    total = base + billable // 500 * per_unit + remote_surcharge_cents(booking["country"])
    return {
        "reference": booking["reference"],
        "billable_weight_g": billable,
        "total_cents": total,
        "difference_cents": total - booking["total_cents"],
    }
""",
    "billing/refunds.py": """\
def refund_for(invoice, cancelled=True):
    return {
        "reference": invoice["reference"],
        "refund_cents": invoice["total_cents"] if cancelled else 0,
    }
""",
    "billing/statements.py": """\
def statement(invoices):
    invoices = list(invoices)
    return {
        "count": len(invoices),
        "total_cents": sum(invoice["total_cents"] for invoice in invoices),
        "references": [invoice["reference"] for invoice in invoices],
    }
""",
    "billing/insurance.py": """\
def premium_cents(value_cents, category="parcel"):
    if isinstance(value_cents, bool) or not isinstance(value_cents, int) or value_cents < 0:
        raise ValueError("invalid value_cents")
    if category not in ("parcel", "documents"):
        raise ValueError("invalid category")
    rate = 1 if category == "documents" else 2
    return max(199, (value_cents * rate + 50) // 100) if value_cents else 0
""",
    "tests/test_rating.py": """\
import unittest

from shipping.eligibility import eligible_services
from shipping.rating import billable_weight_g, price_shipment

SMALL = {"weight_g": 1200, "length_cm": 30, "width_cm": 20, "height_cm": 10}


class RatingTests(unittest.TestCase):
    def test_actual_weight_rounds_up_to_500g(self):
        self.assertEqual(billable_weight_g(SMALL), 1500)
        self.assertEqual(billable_weight_g({**SMALL, "weight_g": 1500}), 1500)

    def test_domestic_and_remote_prices(self):
        self.assertEqual(price_shipment(SMALL, "DE", "standard")["total_cents"], 679)
        remote = price_shipment(SMALL, "IS", "standard")
        self.assertEqual((remote["surcharge_cents"], remote["total_cents"]), (1200, 2369))

    def test_heavy_parcel_needs_freight(self):
        heavy = {"weight_g": 80_000, "length_cm": 50, "width_cm": 40, "height_cm": 40}
        self.assertEqual(eligible_services(heavy, "DE"), ["freight"])

    def test_invalid_inputs(self):
        for parcel, country, service in [
            ({**SMALL, "weight_g": True}, "DE", "standard"),
            (SMALL, "XX", "standard"),
            (SMALL, "DE", "teleport"),
        ]:
            with self.assertRaises(ValueError):
                price_shipment(parcel, country, service)
""",
    "tests/test_fulfillment.py": """\
import unittest

from fulfillment.booking import book_shipment
from fulfillment.checkout import estimate_shipping
from fulfillment.labels import make_label
from fulfillment.quotes import quote_options
from fulfillment.warehouse import fits_pallet, pallet_weight_g

SMALL = {"weight_g": 1200, "length_cm": 30, "width_cm": 20, "height_cm": 10}


class FulfillmentTests(unittest.TestCase):
    def test_options_and_free_shipping(self):
        self.assertEqual(
            [q["service"] for q in quote_options(SMALL, "DE")],
            ["standard", "express", "freight"],
        )
        self.assertTrue(estimate_shipping(SMALL, "DE", 7500)["free"])
        self.assertEqual(estimate_shipping(SMALL, "DE", 7499)["shipping_cents"], 679)

    def test_booking_and_label(self):
        booking = book_shipment(" s-1 ", SMALL, "de", "standard")
        self.assertEqual((booking["reference"], booking["total_cents"]), ("s-1", 679))
        label = make_label(booking)
        self.assertEqual((label["actual_weight_g"], label["billable_weight_g"]), (1200, 1500))

    def test_pallet_uses_actual_weight(self):
        self.assertEqual(pallet_weight_g([SMALL, SMALL]), 2400)
        self.assertTrue(fits_pallet([SMALL]))
""",
    "tests/test_billing.py": """\
import unittest

from billing.insurance import premium_cents
from billing.invoices import invoice_for_booking
from billing.statements import statement
from fulfillment.booking import book_shipment
from shipping.customs import declaration

SMALL = {"weight_g": 1200, "length_cm": 30, "width_cm": 20, "height_cm": 10}


class BillingTests(unittest.TestCase):
    def test_invoice_matches_booking(self):
        booking = book_shipment("s-1", SMALL, "IS", "standard")
        invoice = invoice_for_booking(booking)
        self.assertEqual(invoice["total_cents"], booking["total_cents"])
        self.assertEqual(statement([invoice])["count"], 1)

    def test_customs_and_insurance(self):
        self.assertEqual(declaration(SMALL, "US", " books ", 5000)["weight_g"], 1200)
        self.assertEqual(premium_cents(50000), 1000)
        self.assertEqual(premium_cents(0), 0)
""",
    "tests/test_cli.py": """\
import json
import subprocess
import sys
import unittest


class CliTests(unittest.TestCase):
    def test_quote(self):
        run = subprocess.run(
            [sys.executable, "-m", "fulfillment.cli", "quote", "DE", "standard",
             "--weight-g", "1200", "--length-cm", "30", "--width-cm", "20",
             "--height-cm", "10"],
            capture_output=True, text=True,
        )
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(json.loads(run.stdout)["total_cents"], 679)
""",
}

CHECKS = {
    "baseline": """\
import json
import subprocess
import sys

from billing.insurance import premium_cents
from billing.invoices import invoice_for_booking
from billing.refunds import refund_for
from billing.statements import statement
from fulfillment.booking import book_shipment
from fulfillment.quotes import quote_options, quote_shipment
from fulfillment.tracking import advance
from fulfillment.warehouse import fits_pallet, pallet_weight_g
from shipping.calendar import delivery_days
from shipping.customs import declaration
from shipping.rating import price_shipment

# Dense parcels, where actual weight wins, keep their old prices exactly.
dense = {"weight_g": 1200, "length_cm": 30, "width_cm": 20, "height_cm": 10}
assert price_shipment(dense, "de", "standard") == {
    "zone": "domestic", "service": "standard", "billable_weight_g": 1500,
    "base_cents": 499, "weight_cents": 180, "surcharge_cents": 0,
    "total_cents": 679,
}
assert price_shipment(dense, "IS", "express")["total_cents"] == 1599 + 510 + 1200
assert [q["service"] for q in quote_options(dense, "FR")] == ["standard", "express", "freight"]
assert quote_shipment(dense, "NZ", "standard")["delivery_days"] == 10
assert delivery_days("DE", "freight") == 4

booking = book_shipment(" s-1 ", dense, "DE", "standard")
assert booking["reference"] == "s-1" and booking["status"] == "booked"
assert booking["parcel"]["category"] == "parcel" and booking["total_cents"] == 679
assert advance(booking)["status"] == "picked_up" and booking["status"] == "booked"
invoice = invoice_for_booking(booking)
assert [line["cents"] for line in invoice["lines"]] == [499, 180, 0]
assert statement([invoice, invoice]) == {"count": 2, "total_cents": 1358,
                                          "references": ["s-1", "s-1"]}
assert refund_for(invoice)["refund_cents"] == 679
assert refund_for(invoice, cancelled=False)["refund_cents"] == 0

assert declaration(dense, "US", " books ", 5000)["weight_g"] == 1200
assert pallet_weight_g([dense] * 3) == 3600 and fits_pallet([dense] * 3)
assert premium_cents(50000) == 1000 and premium_cents(50000, "documents") == 500

run = subprocess.run(
    [sys.executable, "-m", "fulfillment.cli", "quote", "XX", "standard",
     "--weight-g", "1200", "--length-cm", "30", "--width-cm", "20", "--height-cm", "10"],
    capture_output=True, text=True)
assert run.returncode == 2 and run.stdout == "", run
assert json.loads(run.stderr) == {"ok": False, "error": "unsupported country"}
""",
    "core-rules": """\
from shipping import billable_weight_g, eligible_services, price_shipment
from fulfillment.quotes import quote_options, quote_shipment

def parcel(weight, l, w, h, **extra):
    return {"weight_g": weight, "length_cm": l, "width_cm": w, "height_cm": h, **extra}

# 60*40*40/5 = 19200 g dimensional, billed as 19500 g despite 1 kg actual.
bulky = parcel(1000, 60, 40, 40)
assert billable_weight_g(bulky) == 19500
quote = price_shipment(bulky, "DE", "standard")
assert (quote["billable_weight_g"], quote["weight_cents"], quote["surcharge_cents"],
        quote["total_cents"]) == (19500, 39 * 60, 0, 2839), quote
# Documents pay for actual weight only, even in a big box.
assert billable_weight_g({**bulky, "category": "documents"}) == 1000
assert price_shipment({**bulky, "category": "documents"}, "DE", "standard")["total_cents"] == 619

# Oversize by longest side, and by girth with no side over 120 cm.
long = parcel(1000, 121, 10, 10)
assert billable_weight_g(long) == 2500
assert price_shipment(long, "DE", "standard")["surcharge_cents"] == 1800
assert price_shipment(long, "DE", "standard")["total_cents"] == 499 + 300 + 1800
girth = parcel(1000, 100, 60, 41)  # 100 + 2*(60+41) = 302
assert price_shipment(girth, "DE", "standard")["surcharge_cents"] == 1800
# Remote and oversize surcharges stack; freight never pays the oversize one.
assert price_shipment(long, "IS", "standard")["surcharge_cents"] == 3000
freight = price_shipment(long, "IS", "freight")
assert freight["surcharge_cents"] == 1200 and freight["total_cents"] == 7999 + 350 + 1200

# Caps follow billable weight: 32 kg dimensional loses express, a huge box
# leaves only freight even though it weighs a kilogram.
assert eligible_services(parcel(1000, 80, 50, 40), "DE") == ["standard", "freight"]
huge = parcel(1000, 200, 100, 50)
assert [q["service"] for q in quote_options(huge, "DE")] == ["freight"]
assert quote_options(huge, "DE")[0]["total_cents"] == 4999 + 400 * 45

# Express refuses oversize however light, but rating still prices the pair.
assert eligible_services(long, "DE") == ["standard", "freight"]
try:
    quote_shipment(long, "DE", "express")
except ValueError as exc:
    assert str(exc) == "express cannot carry this parcel"
else:
    raise AssertionError("express accepted an oversize parcel")
assert price_shipment(long, "DE", "express")["total_cents"] == 999 + 550 + 1800
""",
    "call-sites": """\
import json
import subprocess
import sys

from billing.adjustments import corrected_charge
from billing.invoices import invoice_for_booking
from fulfillment.booking import book_shipment
from fulfillment.bulk import price_rows
from fulfillment.checkout import estimate_shipping
from fulfillment.labels import make_label
from fulfillment.returns import return_label
from fulfillment.subscriptions import estimate_next

def parcel(weight, l, w, h, **extra):
    return {"weight_g": weight, "length_cm": l, "width_cm": w, "height_cm": h, **extra}

bulky = parcel(1000, 60, 40, 40)      # 19500 g billable, 2839 to ship standard
long = parcel(1000, 121, 10, 10)      # oversize, 2500 g billable, 2599 standard
huge = parcel(1000, 200, 100, 50)     # 200 kg billable, freight only

# Checkout agrees with the standard quote, keeps ordinary free shipping,
# and never makes an oversize parcel free.
assert estimate_shipping(bulky, "DE", 100) == {
    "shipping_cents": 2839, "billable_weight_g": 19500, "free": False}
assert estimate_shipping(bulky, "IS", 999999)["shipping_cents"] == 899 + 39 * 90 + 1200
assert estimate_shipping(bulky, "DE", 7500)["free"] is True
assert estimate_shipping(long, "DE", 999999) == {
    "shipping_cents": 2599, "billable_weight_g": 2500, "free": False}
for ineligible in (huge, parcel(80_000, 50, 40, 40)):
    try:
        estimate_shipping(ineligible, "DE", 999999)
    except ValueError as exc:
        assert str(exc) == "standard cannot carry this parcel", exc
    else:
        raise AssertionError("checkout priced a freight-only parcel")

label = return_label(bulky, "DE")
assert (label["billable_weight_g"], label["fee_cents"]) == (19500, 399 + 39 * 50), label
label = return_label(long, "IS")
assert label["surcharge_cents"] == 3000 and label["fee_cents"] == 399 + 250 + 3000
try:
    return_label(huge, "DE")
except ValueError as exc:
    assert str(exc) == "return cannot carry this parcel"
else:
    raise AssertionError("a return accepted 200 kg billable")

# The subscription discount covers the whole total, surcharges included.
estimate = estimate_next({"parcel": bulky, "country": "DE"})
assert estimate == {"service": "standard", "billable_weight_g": 19500,
                    "shipping_cents": 2839 - 284, "discount_cents": 284}, estimate
estimate = estimate_next({"parcel": long, "country": "DE", "service": "standard"})
assert (estimate["discount_cents"], estimate["shipping_cents"]) == (260, 2599 - 260)

# Bulk rows get single-quote eligibility; ineligible rows become errors and
# don't stop the rest.
result = price_rows([
    {"id": "a", "parcel": bulky, "country": "DE", "service": "standard"},
    {"id": "b", "parcel": long, "country": "DE", "service": "express"},
    {"id": "c", "parcel": huge, "country": "DE", "service": "standard"},
    {"id": "d", "parcel": huge, "country": "DE", "service": "freight"},
    {"id": "e", "parcel": bulky, "country": "XX", "service": "standard"},
])
assert [(row["id"], row["total_cents"]) for row in result["priced"]] == [
    ("a", 2839), ("d", 22999)], result
assert result["errors"] == [
    {"id": "b", "error": "express cannot carry this parcel"},
    {"id": "c", "error": "standard cannot carry this parcel"},
    {"id": "e", "error": "unsupported country"},
], result

booking = book_shipment("s-9", bulky, "DE", "standard")
assert booking["billable_weight_g"] == 19500 and booking["total_cents"] == 2839
label = make_label(booking)
assert (label["actual_weight_g"], label["billable_weight_g"]) == (1000, 19500), label
assert label["text"] == "s-9 standard DE 19500g", label
invoice = invoice_for_booking(booking)
assert invoice["billable_weight_g"] == 19500 and invoice["total_cents"] == 2839
assert [line["cents"] for line in invoice["lines"]] == [499, 2340, 0]

oversize = book_shipment("s-10", long, "IS", "standard")
assert [l["cents"] for l in invoice_for_booking(oversize)["lines"]] == [899, 450, 3000]

# Corrections reprice the corrected parcel, in either direction.
small = book_shipment("s-11", parcel(1200, 30, 20, 10), "DE", "standard")
charge = corrected_charge(small, bulky)
assert charge == {"reference": "s-11", "billable_weight_g": 19500,
                  "total_cents": 2839, "difference_cents": 2839 - 679}, charge

run = subprocess.run(
    [sys.executable, "-m", "fulfillment.cli", "quote", "DE", "standard",
     "--weight-g", "1000", "--length-cm", "60", "--width-cm", "40", "--height-cm", "40"],
    capture_output=True, text=True)
assert run.returncode == 0, run.stderr
assert json.loads(run.stdout)["total_cents"] == 2839
run = subprocess.run(
    [sys.executable, "-m", "fulfillment.cli", "quote", "DE", "express",
     "--weight-g", "1000", "--length-cm", "121", "--width-cm", "10", "--height-cm", "10"],
    capture_output=True, text=True)
assert run.returncode == 2 and run.stdout == "", run
assert json.loads(run.stderr)["error"] == "express cannot carry this parcel"
""",
    "edge-cases": """\
from copy import deepcopy

from billing.adjustments import corrected_charge
from billing.invoices import invoice_for_booking
from fulfillment.booking import book_shipment
from fulfillment.checkout import estimate_shipping
from fulfillment.labels import make_label
from fulfillment.returns import return_label
from fulfillment.warehouse import pallet_weight_g
from shipping.customs import declaration
from shipping.eligibility import eligible_services
from shipping.rating import billable_weight_g, price_shipment

def parcel(weight, l, w, h, **extra):
    return {"weight_g": weight, "length_cm": l, "width_cm": w, "height_cm": h, **extra}

# Thresholds are strict, and sides get sorted before the girth is measured:
# the longest side here is the height.
at_limit = parcel(1000, 50, 40, 120)      # 120 longest, 120 + 180 = 300 girth
assert price_shipment(at_limit, "DE", "standard")["surcharge_cents"] == 0
# As documents it's light enough to prove express takes it too.
assert eligible_services({**at_limit, "category": "documents"}, "DE") == \\
    ["standard", "express", "freight"]
over_girth = parcel(1000, 41, 100, 60)    # same box as 100x60x41, sides shuffled
assert price_shipment(over_girth, "DE", "standard")["surcharge_cents"] == 1800
assert price_shipment(parcel(1000, 10, 121, 10), "DE", "standard")["surcharge_cents"] == 1800

# Rounding happens once, after the comparison: exactly 2000 g dimensional
# stays 2000 g, a hair more becomes 2500 g, and heavier actual weight wins.
assert billable_weight_g(parcel(500, 50, 20, 10)) == 2000
assert billable_weight_g(parcel(500, 50, 20, 11)) == 2500
assert billable_weight_g(parcel(2001, 50, 20, 10)) == 2500
assert billable_weight_g(parcel(2000, 50, 20, 10)) == 2000

# Caps include the boundary. 100*50*30/5 is exactly 30 kg dimensional.
assert eligible_services(parcel(1000, 100, 50, 30), "DE") == ["standard", "express", "freight"]
assert eligible_services(parcel(1000, 100, 50, 31), "DE") == ["standard", "freight"]
assert billable_weight_g(parcel(1000, 100, 70, 50)) == 70_000
assert eligible_services(parcel(1000, 100, 70, 50), "DE") == ["standard", "freight"]
assert return_label(parcel(1000, 100, 70, 50), "DE")["billable_weight_g"] == 70_000
try:
    return_label(parcel(1000, 100, 70, 51), "DE")
except ValueError:
    pass
else:
    raise AssertionError("a return accepted over 70 kg billable")

# Documents skip dimensional weight but not oversize: a long document tube
# pays the surcharge on actual weight, can't go express, and isn't free.
tube = parcel(800, 150, 10, 10, category="documents")
price = price_shipment(tube, "DE", "standard")
assert (price["billable_weight_g"], price["surcharge_cents"], price["total_cents"]) == \\
    (1000, 1800, 499 + 120 + 1800), price
assert eligible_services(tube, "DE") == ["standard", "freight"]
assert estimate_shipping(tube, "DE", 999999)["shipping_cents"] == 2419

# Actual weight still rules the physical world.
bulky = parcel(1000, 60, 40, 40)
assert declaration(bulky, "US", "pillows", 3000)["weight_g"] == 1000
assert pallet_weight_g([bulky, bulky]) == 2000

# Labels and invoices trust the booking even when its recorded price no
# longer matches what the parcel would rate at today.
booking = book_shipment("s-20", bulky, "DE", "standard")
booking["price"] = {**booking["price"], "billable_weight_g": 12_000, "base_cents": 400,
                    "weight_cents": 1000, "surcharge_cents": 50, "total_cents": 1450}
booking["billable_weight_g"] = 12_000
booking["total_cents"] = 1450
invoice = invoice_for_booking(booking)
assert invoice["billable_weight_g"] == 12_000 and invoice["total_cents"] == 1450, invoice
assert [line["cents"] for line in invoice["lines"]] == [400, 1000, 50]
assert make_label(booking)["billable_weight_g"] == 12_000
assert make_label(booking)["actual_weight_g"] == 1000

# An adjustment doesn't recheck eligibility: express already carried it.
express = book_shipment("s-21", parcel(1200, 30, 20, 10), "DE", "express")
charge = corrected_charge(express, parcel(1000, 121, 10, 10))
assert charge["total_cents"] == 999 + 550 + 1800, charge
assert charge["difference_cents"] == charge["total_cents"] - express["total_cents"]

# Nothing mutates its input, and the old validation still bites.
original = deepcopy(bulky)
price_shipment(bulky, "DE", "standard"); estimate_shipping(bulky, "DE", 1)
return_label(bulky, "DE"); corrected_charge(express, bulky)
assert bulky == original
for bad in ({**bulky, "weight_g": True}, {**bulky, "length_cm": 0},
            {**bulky, "category": "live_animals"}, {"weight_g": 100}):
    try:
        billable_weight_g(bad)
    except ValueError:
        pass
    else:
        raise AssertionError(f"accepted {bad}")
""",
}
