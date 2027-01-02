# Review — Examples

Worked end-to-end review sessions demonstrating the `review` skill. See [SKILL.md](SKILL.md)
for the method and the output shape, and [REFERENCE.md](REFERENCE.md) for the finding
categories, the verdict rule and the fix loop.

---

## Example 1: Blocking Findings Fixed in One Round

**Context:** PR #42 adds `Order.total()` with tax calculation. The issue's acceptance
criteria: "total includes tax", "an empty order totals 0.0".

### Round 1 — Understand, look, check

```bash
gh pr diff 42                                  # the diff
grep -rn "Order(" src/ tests/                  # callers: src/checkout.py:31, tests/test_orders.py
sed -n 20,45p src/checkout.py                  # the one production caller
```

The signal history holds `🤖✅ Tests Passing — 3 passed` and `Left undone: none`. The test for
the empty order mocks `TaxCalculator`, an internal class. `checkout.py` passes `items=None`
when the cart is empty.

### Round 1 — Answer: `verdict` `rejected`; `report` (posted to the issue)

```
Fix 1, 2 and 3.

What this change does: Adds an Order class with total(), which sums item prices and applies
a tax rate. checkout.py calls it to show the price before confirmation.

1. **Empty cart crashes checkout** (`src/orders/__init__.py:L14`)
   - **Defect:** total() sums self._items, which checkout.py:31 sets to None for an empty cart.
   - **Case:** An empty cart → sum(None) raises TypeError; the "empty order totals 0.0"
     criterion is not met.
   - **Fix:** `items: list = field(default_factory=list)`; keep sum() as is. One line.

2. **Test proves nothing** (`tests/test_orders.py:L8-12`)
   - **Defect:** test_order_total_with_no_items patches src.orders.TaxCalculator, an internal
     collaborator (implement mocking rule, TEMPLATE.md).
   - **Case:** With the mock in place the test passes whether or not total() handles an empty
     order, so finding 1 ships green.
   - **Fix:** Drop the patch; call Order(items=[], tax_rate=0.1).total() and assert 0.0.

3. **items is a public field** (`src/orders/__init__.py:L11`)
   - **Defect:** The dataclass exposes the item list.
   - **Case:** checkout.py appends to it after total() was shown → the displayed total is stale.
   - **Fix:** Rename to `_items`; the constructor keeps the `items` keyword. Two lines.

Not checked: rounding of fractional tax rates — no criterion asks for it.
```

Findings 1 and 2 are BLOCK and 3 is an unwaived WARN by the reviewer's rule, so the verdict
is `rejected` and the report names all three; no tag is printed. The orchestrator posts this as `🤖❌ Review Rejected` and sets
`agent:implementing`.

### Round 2 — `implement` fixes all three; review re-reads the current diff

Answer: `verdict` `approved`; `report`:

```
What this change does: Adds an Order class with total(); an empty order totals 0.0; the
item list is private.

Looks good. Checked: both callers, the three tests through the public interface, the
signal history (5 passed).
```

Its lists, beside the report — both criteria proven by a test, the one listed item accounted for,
nothing for the owner, nothing to fix and no follow-up:

```json
"criteria": [
  {"id": "C1", "criterion": "total includes tax", "asks_unchanged": false,
   "proof": [{"test": "tests/test_orders.py::test_order_total_includes_tax"}]},
  {"id": "C2", "criterion": "an empty order totals 0.0", "asks_unchanged": false,
   "proof": [{"test": "tests/test_orders.py::test_empty_order_totals_zero"}]}
],
"accounted": [
  {"id": "W1", "reason": "test_order_total_with_no_items mocked the calculator; test_empty_order_totals_zero covers the case without the mock."}
],
"needs_owner": [],
"fix_now": [],
"follow_ups": []
```

---

## Example 2: Clean Approval

**Context:** PR #55 adds a `DEFAULT_TIMEOUT` field to `Settings` with its test.

Answer: `verdict` `approved`; `report`:

```
What this change does: Adds DEFAULT_TIMEOUT (30 s) to Settings, its default in src/config.py
like every other field, with one test for the default and one for the override.

Looks good. Checked: the one caller of Settings, extra="ignore" still set, the two tests.
```

```json
"needs_owner": [],
"fix_now": [],
"follow_ups": []
```

That no comment says where the 30 s came from is taste: no input gives a wrong result, so it is
on neither list and the report does not name it. The one criterion is proven by its test and
nothing was listed, so the orchestrator proceeds to `ship`.

---

## Example 3: An Approval That Still Finds Something

**Context:** PR #58 adds `format_total(amount)` to `src/totals.py`. Every criterion is proven.

Answer: `verdict` `approved`; `report`:

```
What this change does: Adds format_total(), which writes an amount with two decimals and the
currency, and uses it on the receipt.

1. **The docstring names the wrong currency** (`src/totals.py:L9`)
   - **Defect:** The docstring says the result ends in "USD"; the code appends "EUR".
   - **Case:** A caller who reads only the docstring strips "USD" and keeps "EUR" in the amount.
   - **Fix:** Write "EUR" in the docstring. One word.

2. **The export leaves out orders after the 100th** (`src/export.py:L22`)
   - **Defect:** export_orders(), which this change does not touch, reads only the first page of
     the order list.
   - **Case:** A shop with 130 orders exports 100 of them, and nothing says so.
   - **Fix:** Follow the next-page link until there is none.
```

```json
"needs_owner": [],
"fix_now": [
  {"title": "The docstring names the wrong currency",
   "why": "src/totals.py:9 says the result ends in \"USD\" while the code appends \"EUR\", so a caller who strips \"USD\" keeps the currency in the amount. Write \"EUR\" in the docstring."}
],
"follow_ups": [
  {"title": "Export every page of the order list",
   "why": "export_orders() in src/export.py reads only the first page of 100 orders, so a shop with 130 orders exports 100 of them without a warning.",
   "waits_on_owner": false}
]
```

Finding 1 is small and sits in a file the change touches; finding 2 is in a file it does not touch.
The pull request goes back to `implement` once for finding 1. The next review finds it fixed, leaves
`fix_now` empty and names finding 2 in `follow_ups` again, so it is opened as an issue after the merge.

---

## Example 4: Escalation After Three Rejections

**Context:** PR #61 moves response formatting into `src/utils/m_response.py`, which now
imports from `src/domain/` — a bounded-context bleed (`src/utils/` is generic, TEMPLATE.md).

| Round | Finding 1 | Why it stands |
|---|---|---|
| 1 | `rejected` | `src/utils/m_response.py` imports `src/domain/`; three callers depend on the util |
| 2 | `rejected` | Import moved, but the validation is now duplicated in `src/utils/` and `src/domain/` |
| 3 | `rejected` | Duplication extracted into a shared helper both contexts import — a God Object candidate per the blast-radius report |

Each rejection is one attempt in the issue's `attempts[]`. After the third the orchestrator
sets `agent:failed`; nobody sets a label by hand. The reviewer posts the escalation and stops:

```bash
gh pr comment 61 --body "$(cat << 'EOF'
## Review Escalation

**Finding:** 1 — bounded-context bleed, src/utils/ imports src/domain/
**Root cause hypothesis:** two valid homes for the shared validation exist; choosing one is
a boundary decision, not a mechanical fix.
**Rounds attempted:** 3
**Status:** UNRESOLVED — merge blocked

**Action required:** a human decides; answer in the issue.
EOF
)"
```

The owner answers in the issue; `refine` records the decision; the retry implements it.
