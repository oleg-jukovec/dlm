# Spec 013: the README API reference says what every function does and who runs the lifecycle

Issue: #28. Depends on: nothing new — the facts this spec publishes are
those of the merged implementation (specs 001-011 retired; the published
contract they left is README.md and the code). Base: README.md and the
merged tree on `main`. Target: v0.1, Tarantool EE 3.3.1+.

## 1. Problem and goals

Issue #28 says the "Two ways to use it" description is too brief:

- neither entry table says what a function does. "Over IPROTO" carries
  Procedure/Arguments/Result; "As a Lua module" carries Function/Result.
  The rules that make up an answer live in the "Lock semantics" bullets,
  and the reader has to reassemble them per function;
- `dlm.init()`/`dlm.free()` get three prose sentences. Who initializes
  the module, when a caller has to do it by hand, what freeing takes
  with it, and how DLM is removed from a cluster are not written down.

Four behaviors of the merged code have no home in README:

- `dlm.free()` drops the whole space, so every lease held at that
  instant dies at once and no holder is told: every lock call answers
  `DLM_NOT_INITIALIZED` until a fresh `init()` restores the space
  (§4 states the short form);
- taking the role out of `roles:` stops nothing and drops nothing
  (`stop` only logs), so a later config that re-enables the role finds
  the surface — and removal from a cluster is an explicit sequence over
  the space and the two stored functions;
- `dlm.init()`/`dlm.free()` must run on the read-write master; today
  only the `DLM_READ_ONLY` row of the Module errors table hints at it;
- the Lua entry point works with no role on the instance: `init()` on
  the read-write master creates the replicating space; §4 publishes
  the manual case, not what the bare `init()` does not install.

Goals:

- G1: every published entry — the six `require('dlm')` exports and the
  two stored procedures — states what it does in a "What it does" cell
  of the entry table where a reader meets it (§4).
- G2: the "As a Lua module" section answers init/free with a short
  lifecycle description — the role owns it, the two manual `init()`
  cases, what `free()` takes with it, the removal sequence — and one
  Lua example showing take, refresh, release and the manual `init()`/
  `free()` pair, the only place the worked example can show the two
  lifecycle entries. The human keeps this description short: no
  per-function prose contract beyond the tables.
- G3: no behavior, argument, verdict, schema, metric or role change:
  the diff is README text and one new pin suite.
- G4: README and its pins cannot drift: a new unit suite reads README
  and asserts the §6 needles, on the model of `dlm_metrics_readme`.
- G5: the three fenced YAML examples stay byte-identical — the
  integration fixtures select and boot them.

## 2. Base: the published surface, unchanged

This spec publishes no new function and changes no existing answer.
The surface it describes:

| entry | both entry points | verdicts (unchanged) |
| ----- | ----------------- | -------------------- |
| `dlm.acquire(name, ttl[, opts])` = `dlm.acquire` (CALL) | same Lua function behind the setuid procedure | grant / refresh / `DLM_IN_USE` / `DLM_ILLEGAL_PARAMS` / `DLM_NOT_INITIALIZED` |
| `dlm.release(name, token)` = `dlm.release` (CALL) | same Lua function behind the setuid procedure | delete / `DLM_NOT_FOUND` / `DLM_STALE_TOKEN` / `DLM_ILLEGAL_PARAMS` / `DLM_NOT_INITIALIZED` |
| `dlm.init()`, `dlm.free()` | Lua only, no wire names | idempotent schema create/drop; `DLM_READ_ONLY` on a follower |
| `dlm.iterate_expired(task or space)` | Lua only, an iterator has no msgpack shape; the role installs the process global for GC tasks | an expiry-ordered pass cut at the first live lease |
| `dlm._VERSION` | Lua only | semver string |

The data model, the wire argument/result shapes, the error kinds, the
metrics catalog and the v0.1 limits AGENTS.md fixes are not touched.
The README facts other suites already pin stay where they are: the
"no configuration parameters" note (`fixture.assert_installation_note`)
and the six Metrics needles (`dlm_metrics_readme`).

## 3. Structure of the improved description

All inside the existing "Two ways to use it" section:

1. the "Over IPROTO" table and the "As a Lua module" table each gain a
   "What it does" column between the entry name and the argument/result
   columns; the other columns keep their text;
2. "### As a Lua module" keeps its table and gains the §4.3 body: a
   Lua example demonstrating the lifecycle and a short description of
   who initializes and frees the module; the section keeps the
   same-functions sentence and one pointer to Arguments and Lock
   semantics, and loses the two prose paragraphs §5 accounts for;
3. nothing else in README changes: the three YAML examples, the
   "## API" subsections it already had ("Arguments", "Lock semantics",
   "Access", "Module errors", "Core errors", "Metrics") and the GC
   pairing section keep their text.

## 4. Normative wording

The human reviews this wording at GATE 1, and rewords it again on the
implementation PR when a review asks for less. The implementation PR
applies the current §4 verbatim; every edit to it carries into the §6
needles in the same PR, since the needles are drawn from this text.

### 4.1 The "Over IPROTO" table becomes

```markdown
| Procedure     | What it does                                                                   | Arguments                                        | Result               |
| ------------- | ------------------------------------------------------------------------------ | ------------------------------------------------ | -------------------- |
| `dlm.acquire` | takes the named lock for `ttl` seconds and answers the token that now holds it | `name` string, `ttl` integer, `opts` map or none | `{token = <string>}` |
| `dlm.release` | deletes the lock when the token matches the one that holds it                  | `name` string, `token` string or `nil` / `NULL`  | `NULL`               |
```

### 4.2 The "As a Lua module" table becomes

```markdown
| Function                             | What it does                                                                                                          | Result                                               |
| ------------------------------------ | --------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------- |
| `dlm.acquire(name, ttl[, opts])`     | takes the named lock for `ttl` seconds, refreshes a lease the carried token holds, refuses a lock another token holds | `{token = <string>}`                                 |
| `dlm.release(name, token)`           | deletes the lock when `token` is the one holding it                                                                   | nothing                                              |
| `dlm.init()`                         | creates the lock space; the DLM role calls it, an application normally does not                                       | nothing                                              |
| `dlm.free()`                         | drops the lock space and every lease in it                                                                            | nothing                                              |
| `dlm.iterate_expired(task or space)` | hands a GC task an iterator over the expired leases, cut at the first live one; the DLM role installs it for GC tasks | iterator over the rows expired before the pass began |
| `dlm._VERSION`                       | the module version                                                                                                    | a semver string                                      |
```

After the example the section keeps its same-functions sentence and one
pointer to Arguments and Lock semantics; §4.3 carries both.

### 4.3 The body of "As a Lua module"

The section body in full — the §4.2 table again, then the example and
the lifecycle description that replace the two prose paragraphs. The
human review on the implementation PR cut the per-function contract
and the long Lifecycle subsection to this: a short description and one
Lua example demonstrating the lifecycle.

````markdown
| Function                             | What it does                                                                                                          | Result                                               |
| ------------------------------------ | --------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------- |
| `dlm.acquire(name, ttl[, opts])`     | takes the named lock for `ttl` seconds, refreshes a lease the carried token holds, refuses a lock another token holds | `{token = <string>}`                                 |
| `dlm.release(name, token)`           | deletes the lock when `token` is the one holding it                                                                   | nothing                                              |
| `dlm.init()`                         | creates the lock space; the DLM role calls it, an application normally does not                                       | nothing                                              |
| `dlm.free()`                         | drops the lock space and every lease in it                                                                            | nothing                                              |
| `dlm.iterate_expired(task or space)` | hands a GC task an iterator over the expired leases, cut at the first live one; the DLM role installs it for GC tasks | iterator over the rows expired before the pass began |
| `dlm._VERSION`                       | the module version                                                                                                    | a semver string                                      |

```lua
local dlm = require('dlm')

-- Take the lock: the answer carries the token that holds it.
local taken = dlm.acquire('report-builder', 60)

-- Re-acquire with the held token: the lease is refreshed.
dlm.acquire('report-builder', 60, {token = taken.token})

dlm.release('report-builder', taken.token)

-- Wait up to 10 seconds for a lock somebody else may hold.
local held = dlm.acquire('report-builder', 60,
                         {token = 'me', timeout = 10})
dlm.release('report-builder', held.token)

-- The DLM role calls init() as its config-apply pass; this pair is
-- the manual case: free() drops the lock space and every lease in
-- it, init() restores the lock calls.
dlm.free()
dlm.init()
```

`dlm.acquire` and `dlm.release` are the same functions the two stored
procedures run, so both entry points behave identically. Arguments
and Lock semantics below state the rules every answer follows.

The DLM role owns the module's lifecycle: it calls `dlm.init()` on
the read-write master as its config-apply pass, and a follower defers
the job until an election promotes it. An application calls
`dlm.init()` by hand only to restore the space after a `dlm.free()`
or to use the Lua API on an instance that runs no role. `dlm.free()`
ends every lease it holds and tells no holder: lock calls answer
`DLM_NOT_INITIALIZED` until `dlm.init()` runs again. Removing DLM
from a cluster is taking the role out of every instance's `roles:`,
then `dlm.free()` plus `box.schema.func.drop('dlm.acquire')` and
`box.schema.func.drop('dlm.release')` on the read-write master.
````

## 5. What moves out of "As a Lua module"

No fact loses its home; a deleted sentence either moves into the §4.2
table cell or the §4.3 lifecycle paragraph, or is already published
elsewhere in README:

| deleted from the section | home |
| ------------------------ | ---- |
| "`dlm.init()` and `dlm.free()` have no stored procedures behind them: they create and drop the lock space, and an application normally never calls them because the role does." | §4.2 `init` cell ("the DLM role calls it, an application normally does not") + §4.3 lifecycle paragraph; "The role registers exactly two stored procedures" already limits the wire surface, and Access repeats the registration |
| "`dlm.free()` leaves the two procedures registered and callable: they answer `DLM_NOT_INITIALIZED` until the next `dlm.init()`." | §4.3 lifecycle paragraph ("ends every lease it holds and tells no holder: lock calls answer `DLM_NOT_INITIALIZED` until `dlm.init()` runs again") |
| the whole `dlm.iterate_expired` paragraph (iterator contract; the role installs the global because require sets none; a task names one string) | §4.2 `iterate_expired` cell ("the DLM role installs it for GC tasks") + the GC pairing section, which names `dlm.iterate_expired` as "a cutter the DLM role installs in every instance of the group" |

## 6. The pin: `test/unit/readme_api_test.lua`

One new unit suite — reading README is pure Lua, so it sits at the
cheapest level per CONTRIBUTING. It reads the README of the checkout
through the unit fixture that already locates the tree
(`contract.repo_root()`), collapses whitespace (`:gsub('%s+', ' ')`),
and asserts literal needles, exactly as `dlm_metrics_readme` pins the
catalog table. Group `dlm_readme_api`; one case per claim; a case
collects its missed needles and states one
`t.assert_equals(missing, {})`.

| test | needles |
| ---- | ------- |
| `test_both_entry_tables_carry_a_what_it_does_column` | the header cell `What it does` occurs exactly twice in README |
| `test_the_lua_table_says_what_each_export_does` | `takes the named lock for `ttl` seconds, refreshes a lease`; `deletes the lock when `token` is the one holding it`; `creates the lock space; the DLM role calls it`; `drops the lock space and every lease in it`; `cut at the first live one; the DLM role installs it for GC tasks`; `the module version` |
| `test_the_wire_table_says_what_each_procedure_does` | `takes the named lock for `ttl` seconds and answers the token`; `deletes the lock when the token matches the one that holds it` |
| `test_the_lua_module_section_states_the_lifecycle` | `The DLM role owns the module's lifecycle`; `calls `dlm.init()` on the read-write master as its config-apply pass`; `ends every lease it holds and tells no holder`; `box.schema.func.drop` |
| `test_the_lua_module_section_states_the_manual_init_cases` | `to restore the space after a `dlm.free()``; `to use the Lua API on an instance that runs no role` |
| `test_the_lua_module_section_shows_the_lifecycle_example` | `local taken = dlm.acquire(`; `dlm.acquire('report-builder', 60, {token = taken.token})`; `dlm.release('report-builder', taken.token)`; `the manual case: free() drops the lock space` and `dlm.free() dlm.init()` each occur exactly once in README |

The suite obeys the pinned doctrine, and three cross-suite constraints
bind its text:

- `dlm_errors_test.lua` sweeps every Lua source under `test/` for a
  published kind quoted as a literal. A needle may carry a `DLM_*`
  name only inside a longer phrase in backticks, never as a bare
  `'DLM_IN_USE'` / `"IN_USE"` literal;
- `suite_audit_test.lua` reads the file as text: the `---` header, the
  `-- <name> checks that ` line before each test, single-clause names,
  no banned pattern inside a needle;
- the needles are drawn from §4 verbatim: a rewording of §4 — at GATE
  1 or on the implementation PR — re-draws the needles from the applied
  text in the same commit range, and the spec's needle table follows
  the applied wording, not the other way round.

## 7. Acceptance criteria

Machine-checked:

- AC-1: `make deps`, `make lint`, `make test`, `make test-integration`
  pass on Tarantool EE 3.3.1 with the new suite collected (the audit
  suite holds it to the same naming/comment/assertion rules as every
  other file).
- AC-2: `test/unit/readme_api_test.lua` exists, carries group
  `dlm_readme_api` and all six §6 tests, and passes: README holds
  every §6 needle.
- AC-3: the implementation diff touches only `README.md`,
  `test/unit/readme_api_test.lua` and this spec where a human review
  on the PR reworded §4; no line of the three fenced YAML examples
  changes — the integration suites' example selectors match exactly
  their block, which the integration gate itself proves.
- AC-4: the pre-existing README pins still pass unchanged:
  `fixture.assert_installation_note` and the `dlm_metrics_readme`
  needles (no gate change needed).

Review-verified:

- AC-5: every §5 "deleted" row is gone from "As a Lua module" and its
  home in the same column reads it; no fact is stated twice in the
  same words in two sections (the entry-table one-liners summarize,
  they do not restate §4 blocks).
- AC-6: the applied README text matches §4 byte for byte (modulo an
  edit the human asked for and recorded on the PR), and §6's needles
  were re-drawn from what was applied.

## 8. Out of scope

- `CHANGELOG.md` — the issue excludes it.
- What the human review on the implementation PR cut from README: the
  per-function prose contract (the acquire verdict list, the release
  refusal order, the cutter contract) and the long Lifecycle prose
  (removing the role from `roles:` stops nothing and drops nothing,
  what a bare `init()` does not install, what survives a
  `free()`). They stay unpublished; the merged behavior is unchanged.
- Any change to dlm's behavior, arguments, verdicts, schema, role or
  metrics: this spec publishes documentation of the merged code, and
  every §1 "no home" fact is already what the code does. In
  particular: no stored procedures for init/free, and no change to
  what `free()` leaves.
- CONTRIBUTING.md: the doctrine this suite joins is already written
  there; the new file follows it rather than changing it.
- The other README sections ("Lock semantics", "Access", "Module
  errors", "Core errors", "Metrics", the GC pairing text) and the
  three YAML examples.
- `acquired_at` (spec 012 gap G-6): still unpublished, still not
  documented.
