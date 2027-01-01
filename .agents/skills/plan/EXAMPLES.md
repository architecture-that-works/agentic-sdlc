# Plan — Examples

Golden end-to-end session demonstrating the `plan` skill. See [SKILL.md](SKILL.md) for the
quick-start and [REFERENCE.md](REFERENCE.md) for the full PRD schema and decomposition rules.

The session below continues from the `refine` and `architect` examples. See
[refine/EXAMPLES.md](../refine/EXAMPLES.md) and
[architecture/EXAMPLES.md](../architecture/EXAMPLES.md) for the preceding sessions.

---

## Example 1: Decomposing the SSE Streaming Endpoint PRD

**Inputs available:**
- Agent Brief: SSE Streaming Endpoint (from `refine`)
- Blast-radius report: `docs/arch/blast-radius.md` (from `architect`)

### Step 1 — Deduplicate

```bash
# Search open issues
gh issue list --search "SSE streaming endpoint" --json number,title,state
# → []

gh issue list --search "stream Claude" --json number,title,state
# → []

# Check .out-of-scope.md
grep "^## " .out-of-scope.md
# → ## Embedded web framework (FastAPI/Flask) in the hello-world starter   (FastAPI rejected — not relevant to this SSE work)
# SSE itself is not rejected — proceed.
```

No duplicates found. No rejected concepts re-proposed.

### Step 2 — Publish the Lean PRD into the parent issue

The PRD is written into the parent issue's body, between the `<!-- AGENT-PRD:BEGIN -->` and
`<!-- AGENT-PRD:END -->` markers — no new issue, and no label:

```markdown
<!-- AGENT-PRD:BEGIN -->
## Lean PRD

**Problem Statement**
Browser clients need to receive Claude completion tokens in real time. Today the only
endpoint is GET /hello, which returns a complete response. Success: a client can open
GET /stream?q=<prompt> and receive tokens as they arrive without polling.

**User Stories**
- As a browser developer, I want to stream Claude responses token-by-token, so that
  users see output immediately instead of waiting for the full completion.
- As a browser developer, when I submit an empty prompt, I want a 400 error, so that
  I know the request was malformed before the stream opens.
- As a browser developer, when Claude returns an error, I want a `data: error <message>`
  event followed by connection close, so that I can display the failure gracefully.

**Tracer Bullet**
GET /stream?q=hello → three hardcoded tokens → data: [DONE] → connection closes.
No Claude integration yet — proves SSE framing only.

**Implementation Decisions**
- Endpoint: GET /stream, query param q (string, max 1 000 chars, required)
- Response: Content-Type: text/event-stream; each event: `data: <token>\n\n`
- Terminal event: `data: [DONE]\n\n`
- Error response: HTTP 400 if q missing; `data: error <message>` on Claude failure

**Testing Decisions**
- Event framing (module): the server's request-routing table gains rows for /stream with and without q; a new test for the token-to-event framing, new behaviour, with the Claude SDK mocked at its boundary
- Stream end to end (integration): one new test — a real HTTP request reads ≥ 1 data: event followed by data: [DONE]
- No new smoke test: the existing health-check smoke test already proves the server starts

**Out of Scope**
- Multi-turn streaming — deferred: single call first
- Authentication on /stream — deferred: separate bounded context
- WebSocket alternative — rejected: SSE is sufficient (unidirectional)
<!-- AGENT-PRD:END -->
```

### Step 3 — Decompose into child issues

Each child is a `title`, its `sections` (one per heading of the issue template) and the
`needs_owner` hint — never a label, estimate or priority (refine sizes each child), and never
an issue plan opens itself. The orchestrator opens every child through its one issue-opening
function, `New-AgentIssue` (`lib/GitHub.ps1`): a title and a body only, ending with
`Parent: #<n>`. Refine runs on each child when it opens, like any issue. A child with `needs_owner` gets a planner note in its body,
so refine checks the decision with the owner.

```json
"children": [
  {
    "title": "feat(streaming): tracer bullet — GET /stream returns SSE token sequence",
    "needs_owner": false,
    "sections": {
      "Goal": "Prove the full SSE pipe works end-to-end with hardcoded tokens.",
      "Description": "Implement the minimal GET /stream endpoint that streams three hardcoded tokens and emits data: [DONE]. No Claude integration yet — validates SSE framing only.",
      "Requirements": [
        "GET /stream returns Content-Type: text/event-stream",
        "Response body: data: token1, data: token2, data: token3, data: [DONE]",
        "Connection closes after [DONE]"
      ],
      "Acceptance Criteria": [
        "pytest: assert response Content-Type is text/event-stream",
        "pytest: assert event sequence equals [token1, token2, token3, [DONE]]",
        "CI passes"
      ]
    }
  },
  {
    "title": "feat(streaming): integrate Claude streaming SDK into GET /stream",
    "needs_owner": false,
    "sections": {
      "Goal": "Replace hardcoded tokens with a real Claude completion stream.",
      "Description": "Wire the Claude SDK streaming call into the tracer-bullet endpoint. The API key is read from Settings.",
      "Requirements": [
        "Claude SDK streaming call per connection; q param forwarded as user message",
        "Each token emitted as data: <token>; the stream ends with data: [DONE]",
        "HTTP 400 returned if q is absent",
        "data: error <message> emitted on Claude error, then the connection closes"
      ],
      "Acceptance Criteria": [
        "pytest (mocked Claude): token sequence matches mock response",
        "pytest: missing q returns HTTP 400",
        "pytest: Claude error emits data: error <message> then closes"
      ]
    }
  },
  {
    "title": "test(streaming): end-to-end integration test for GET /stream",
    "needs_owner": true,
    "sections": {
      "Goal": "Verify the SSE endpoint against a real HTTP client.",
      "Description": "An integration test makes a real HTTP request to a running server and parses the SSE event stream. It needs a real Claude API key in CI, which only the owner can provide.",
      "Requirements": [
        "The test starts a real server instance (localhost, ephemeral port)",
        "The client reads SSE events until [DONE]",
        "It asserts at least one token arrives before [DONE]"
      ],
      "Acceptance Criteria": [
        "The integration test passes with a real Claude API key in CI"
      ]
    }
  }
]
```

### Outcome

Plan session produces:

- 1 Lean PRD, in the parent issue's body
- 3 child issues, opened by the orchestrator without labels: 2 refined straight to the queue,
  1 with a planner note (`needs_owner`), whose question refine puts to the owner. A PR
  that waits for the owner is held at `human:approval` by ship, never by a label set at creation
- No duplicates found; no `.out-of-scope.md` entries violated
- Multi-turn streaming and auth appended as `## ` sections to `.out-of-scope.md` in the implementing PR

**Next:** `implement` session opens Issue #1 (tracer bullet) and enters the RED phase.

---

## Example 2: Docs read on an implementation plan

An issue below the epic size asks for a new application setting, a default in `src/config.py`. `pydantic-settings` is central
to the change, `uv.lock` pins it at 2.16.4, and its docs site is versioned, so plan reads that
version's page on an approved host and answers:

```json
"docs_read": {
  "entries": [
    {
      "package": "pydantic-settings",
      "version": "2.16.4",
      "url": "https://docs.pydantic.dev/2.16/concepts/pydantic_settings/",
      "practice": "Declare the setting as a typed field with its default on the Settings class; never read os.environ directly."
    }
  ]
}
```

The orchestrator writes it under the plan:

```markdown
### Docs read

- pydantic-settings 2.16.4 — https://docs.pydantic.dev/2.16/concepts/pydantic_settings/ — Declare the setting as a typed field with its default on the Settings class; never read os.environ directly.
```

A typo fix in a docstring uses no package, so plan reads nothing:

```json
"docs_read": { "none_reason": "A docstring typo fix — no package is new or central to it." }
```

```markdown
### Docs read

none — A docstring typo fix — no package is new or central to it.
```
