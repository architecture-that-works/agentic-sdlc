# TDD — Reference

Deep-dive reference for the `implement` skill. See [SKILL.md](SKILL.md) for the overview, scope,
and quick start. See [EXAMPLES.md](EXAMPLES.md) for worked Red-Green-Refactor sessions.

---

## Coding Principles

The single shared standard that `implement` and `review` enforce. Skills cite this section
by path (`.agents/skills/implement/REFERENCE.md` § Coding Principles); rules are not duplicated.

1. **Prefer simple over clever.** The most readable solution wins. Between two correct
   implementations, the simpler one is right. A one-liner that needs decoding is not simple.
2. **No speculative abstractions.** Build exactly what a failing test requires. Extract to a helper
   only once the pattern appears three times, or earlier when two copies are one concept that
   changes for the same reason (Rule of Three — `TEMPLATE.md`). A helper with one
   caller and no domain name is inlined.
3. **Declare what you defer.** A simplification the issue does not need resolved now goes under
   `Left undone:` in the closing note, naming its follow-up by its title in `follow_ups` — never
   as a marker comment in the code, and never an issue you open yourself. Never deferred: validation at a trust boundary, error handling that prevents data
   loss, security.
4. **Decisions are pure; I/O sits at the edges.** Covers Python in `src/` and the PowerShell
   orchestrator in `.github/orchestrator/`. Every function is one of three kinds:
   - **Decision** — takes inputs and returns an output, nothing else. It calls nothing that
     reaches GitHub, the file system, a subprocess or the engine; it does not read the clock or
     the environment (`.env`, `$env:`), and it does not log or write to the console. It takes
     "now" and any setting as parameters. It may read the module's immutable config tables
     (`$StateLabels`, the tiers, the path lists).
   - **Edge** — does one effect and is named for it: `Get-`/`Set-`/`Add-`/`Write-`/`Invoke-` in
     PowerShell, `read_`/`write_`/`send_` in Python. It may call one decision and switch on the
     value it returns, and hold its own mechanics (retry, turning an error into an exception, a
     guard for a missing input). Beyond a plain check (below) it never builds a condition from
     raw data in-line — the test is "does the condition compare raw data, or the name a decision
     returned?" Parsing a tool's raw output into records (joining the non-blank lines of an
     engine reply, `ConvertFrom-Json` of `gh` output) is edge mechanics; any other branch on
     that content belongs in a decision.
   - **Composing edge** — only runs edges and decisions in a fixed order. It branches only on
     names a decision returned or on its own mechanics (exit code, retry, a guard for a missing
     input), and on raw data only by a plain check. A path with a name of its own is a private
     edge it calls.

   One exception, for all three: a plain check (empty, equal, present) used once stays in its
   line. A decision with more than one outcome, or a check used twice, is its own function.

   A class holds data or wraps exactly one external resource (the interface Dependency Inversion
   asks for); a method that decides changes no script-scope or instance state.

   PowerShell — before, the label choice hides inside the `gh` call:

   ```powershell
   function Set-IssueOutcome($Number, $Verdict) {
       $label = if ($Verdict -eq 'approved') { 'agent:shipped' } else { 'agent:implementing' }
       gh issue edit $Number --add-label $label
   }
   ```

   After — the decision is pure and the edge only does the call:

   ```powershell
   function Get-OutcomeLabel([string]$Verdict) {
       if ($Verdict -eq 'approved') { 'agent:shipped' } else { 'agent:implementing' }
   }
   function Set-IssueOutcome($Number, $Verdict) {
       gh issue edit $Number --add-label (Get-OutcomeLabel $Verdict)
   }
   ```

   Python — before, `do_GET` compares the path while it writes the response:

   ```python
   def do_GET(self) -> None:
       if self.path == "/healthz":
           self._respond(200, "text/plain", b"ok")
       else:
           self._respond(404, "text/plain", b"Not Found")
   ```

   After — `_route` decides, `do_GET` is the edge that writes what it returns:

   ```python
   def _route(path: str) -> tuple[int, str, bytes]:
       if path == "/healthz":
           return 200, "text/plain", b"ok"
       return 404, "text/plain", b"Not Found"


   def do_GET(self) -> None:
       self._respond(*_route(self.path))
   ```

---

## Test Strategy

The one statement of how every test is chosen — application tests and the orchestrator's alike.
Other documents cite this section by path (`.agents/skills/implement/REFERENCE.md` § Test
Strategy) and do not restate it. Each issue adds the fewest tests that prove its behaviour, so
the suite grows with the behaviour, not with the issue count.

1. **Test each behaviour at the lowest level that can catch its bug** — module behaviour first,
   then integration between modules, then one smoke test.
2. **One case per class of input and one per boundary.** Two inputs that take the same path to
   the same outcome are one case.
3. **A new case is a row in an existing table before it is a new test** — a pytest `parametrize`
   entry or a Pester `-ForEach` row. A new test, or a new test file, is only for new behaviour.
4. **Delete a test that only repeats what another test already proves.**

The strategy refines *Tests follow behaviour* (`TEMPLATE.md`): a test is named after its
behaviour, and a source file needs no test file of its own.

---

## Red Phase — Full Decision Tree

### Pre-conditions

1. Read the full test suite once before writing any new test.
2. Read the relevant bounded context rows from `CONTEXT.md` (`TEMPLATE.md` for a template-owned path).
3. Identify the public interface under test — never the implementation.

### Writing the failing test

**Rule 1 — One assertion per test.**
Each test verifies exactly one behaviour. Multiple assertions in one test hide which
behaviour is broken when the test fails.

**Rule 2 — Name the observable behaviour, not the method.**
`test_order_total_includes_tax` not `test_total`.

**Rule 3 — The test must fail before any implementation.**
Run `uv run pytest -x tests/path/to/test_module.py::test_function` and confirm it
fails with the right error. If it passes without implementation, the test is vacuous
and must be rewritten.

**Rule 4 — Mocking boundary rule.**
Mocks are allowed only at system boundaries:

| Allowed mock target | Reason |
|---------------------|--------|
| External HTTP APIs (Claude, third-party services) | Process boundary |
| Database / filesystem | I/O boundary |
| `datetime.now`, `time.time`, `uuid.uuid4` | Non-deterministic state |
| `subprocess.run`, `os.system` | Process fork boundary |

Never mock:
- Internal functions in the same module
- Internal classes or collaborators the implementation owns
- Business logic functions called by the unit under test

**Common mistake: mocking to avoid side effects.**
If the side effect is local (e.g., a dict update, an in-memory list append), test through
it — do not mock it away. Mocking internal state is testing implementation, not behaviour.

---

## Green Phase — Minimal Implementation Rules

**The Minimum Viable Implementation (MVI) rule.**
Write exactly and only the code needed to make the current failing test pass.

Allowed heuristics:
- Hardcode the return value if the test uses a single known input.
- Use `raise NotImplementedError` for branches not yet tested.
- Empty body for classes — only add what tests demand.

Forbidden patterns:
- Adding logic for a case not yet tested ("I'll need this later").
- Extracting abstractions (helper functions, base classes) before there is duplication.
- Writing more than one test's worth of code per Green phase.

---

## Refactor Phase — Deep Module Checklist

After GREEN, apply this checklist in order. Stop at the first item that changes code;
re-run the full test suite; repeat from the top.

1. **Duplication:** Is any logic repeated in two or more places? Extract behind the interface.
2. **Interface width:** Can any public method be removed or merged without losing expressiveness?
3. **Leaking internals:** Does the public interface expose an implementation detail (a class
   name, a data structure type, an algorithm parameter)? Replace with a stable abstraction.
4. **Responsibility count:** Does this module own more than one domain concept? If yes, split.
5. **Naming clarity:** Do all public identifiers name the domain concept, not the mechanism?
6. **Unasked-for code:** Options, wrappers, type conversions, config knobs and "for later"
   branches that no acceptance criterion and no `fixed` item (SKILL § What you discover)
   needs. Delete.
7. **Moved code:** Any error handling or validation the move dropped. Restore it.

---

## pytest Fixture Conventions

### Fixture scope selection

| Scope | Use when | Do NOT use when |
|-------|----------|-----------------|
| `function` (default) | Any state that can be mutated by the test | Never upscope to session to save time |
| `module` | Read-only expensive objects shared across a file | Object has mutable state |
| `session` | Read-only constants or immutable connections | Object can be mutated |

**Rule:** Prefer `function` scope. Opt up only when the cost is proven (e.g., real network call).

### Fixture file location

- Fixtures that apply to one test module: define them in that module.
- Fixtures that apply to one test directory: define them in `tests/<dir>/conftest.py`.
- Fixtures that apply to the full suite: define them in `tests/conftest.py`.
- Never define fixtures in `conftest.py` that are only used in one test module.

---

## Parametrize Patterns

### When to use `@pytest.mark.parametrize`

Use parametrize when:
- Two or more test cases verify the same behaviour with different inputs.
- The test body would be identical except for the input/expected values.

Do NOT use parametrize when:
- Each case has different setup or teardown.
- Each case tests a meaningfully different behaviour (give them separate names).

### Parametrize format

```python
@pytest.mark.parametrize(
    "input_val,expected",
    [
        (0, 0.0),
        (10, 1.0),
        (-5, -0.5),
    ],
    ids=["zero", "positive", "negative"],
)
def test_normalise_score(input_val, expected):
    assert normalise_score(input_val) == expected
```

**Rule: always provide `ids`** when the parameter values are not self-explanatory. IDs appear
in the failure message and in `pytest -v` output — they are the reader's only context.

---

## Coverage Threshold

The project's coverage floor is enforced by `pyproject.toml`. Do not lower it. Do not skip
lines with `# pragma: no cover` unless the line is an `if TYPE_CHECKING:` guard or a
`__main__` block.

To run with coverage locally:

```bash
uv run pytest --cov=src --cov-report=term-missing
```

Lines that cannot be tested must be justified by a comment — if you cannot justify the
exemption in one sentence, the line should be tested instead.

---

## Acceptance Criteria Traceability — Full Rules

Each acceptance criterion is covered by a test, existing or new, at the lowest level that can
catch it (§ Test Strategy). The tracing is checked during `review`:

1. Read the acceptance criteria in the GitHub Issue.
2. For each criterion, find what proves it:
   - An existing test already proves it — it needs no new test. Name that test in the closing
     note's `implemented` list; when no criterion needed a change, set `already_met` to true.
   - A docs or config criterion — it is verified by the check or lint gate that guards it, not
     by a test.
   - Otherwise — write the test, as a row in an existing table where one fits, before declaring
     that criterion GREEN.
3. A test of the fix of a `fixed` item (SKILL § What you discover) traces to that item: keep it.
4. If a test the change adds or touches cannot be traced to any criterion or `fixed` item, it is one of:
   - Implementation detail masquerading as a test — delete it.
   - An undiscovered acceptance criterion — add it to the issue before keeping the test.

**Tracer bullet rule:** The first criterion in any issue is always the tracer bullet. The
tracer bullet test must be RED before any other test is written.
