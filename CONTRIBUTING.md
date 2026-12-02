# Contributing to dlm

Developer-facing guide: toolchain, test gates and repository
conventions. For the user-facing description and installation see
README.md.

## Toolchain

The module requires Tarantool 3.3.1 or newer (CE or EE) and `tt`.
All commands run from the repository root.

## Test gates

```sh
make deps             # tt rocks make + pinned test rocks
make lint             # luacheck over the whole tree
make test             # luatest over test/unit
make test-integration # luatest over test/integration
```

`make deps` pins luatest 1.4.5, luacheck 0.26.0 and expirationd
1.7.0. DLM depends on neither expirationd nor metrics: expirationd is
installed for the GC integration suite, which boots the expirationd
role beside `roles.dlm`. No metrics rock is installed at all: the
Tarantool 3 binary carries the module itself and its version follows
the build, and the metrics suites adapt to the module the instance
actually loads - where it cannot declare collector labels, dlm
publishes five of the six catalog entries and the suites pin that
direction instead of the labeled one.

Every PR must pass all four. While there is no CI, these commands are
the gate: the reviewer re-runs them on a real Tarantool 3.3.1
environment and records the output in the review.

## Writing tests

Four rules, and the rest of this section is how they are held:

- a test drives only the published surface of dlm;
- every test reads as arrange, act, assert;
- every test covers one case, and its name says the case;
- keep the suite simple and obvious.

`test/unit/suite_audit_test.lua` enforces the mechanical part of this
over every file under `test/`, so a pattern below is refused by the
suite, not argued about in review.

### What a test may drive

An assertion about a verdict, an answer shape or the state of the lock
table comes from one of these drivers:

| driver | reached by | what it answers |
| ------ | ---------- | --------------- |
| `require('dlm')` exports | in-process Lua, host or instance | the six exports' own answers, in dlm's error kinds |
| `dlm.acquire`, `dlm.release` | net.box `CALL` over IPROTO | the wire shape of every verdict, pairs intact |
| `require('dlm.errors')` | host Lua | the published kind pairs and `errors.is` |
| `require('roles.dlm')` entries | host Lua (`validate`), instance (`apply`) | the role's accept and refuse of a config entry |
| the metrics catalog | `require('metrics')` collectors | which entries dlm registered and what they observed |
| the GC hook in an expirationd task | the documented task, plus `require('expirationd').stats` | what a pass decided |
| `dlm.iterate_expired` | in-process call with the documented task or space argument | the rows a pass hands over |

Whether a row is present, and how many are, are not read from rows.
They are read from the published instruments that already exist for
them: the `dlm_locks_stored` gauge, the `dlm_locks_expired_total`
counter, expirationd's own task stats, and for row content the fencing
verdicts of `acquire` and `release` — a refresh that converges on the
carried token proves the row is there and holds that token, a foreign
token answered `DLM_IN_USE` proves the same, a release answered
`DLM_STALE_TOKEN` proves the row exists under another token.

Facts about the environment a verdict came out of stay readable,
because they are not dlm's state: `box.info` (read-only flag, election
state, identity, synchronous-queue owner), `box.cfg` and its MVCC
accessor, `box.status`, `box.func[<name>]` existence, `require('config')`
of a live instance, the module's own `_VERSION`, the chunk source of a
loaded function (`debug.getinfo`), the log output an instance wrote
while the config applier ran, and the files on disk. A probe may
describe where an instance stands; it may not read what dlm stored.

### Fakes

One group may substitute a third-party module dlm integrates with
optionally — `metrics` — at the loader level, and reload dlm's modules
so the stand-in is in place when dlm first resolves them: no booted
Tarantool can be made to lack its built-in metrics module, and "the
integration is optional and never reaches the caller" is a published
contract. The stand-in is `test/unit/metrics_degradation_test.lua`, the
only file in the tree allowed to touch `package.loaded` or
`package.loaders`, and only to put the stand-in in place. Only `metrics`
may be substituted; the stand-in never fabricates a dlm answer, and the
assertion in such a group is still dlm's own published answer plus the
stand-in's own ledger.

### Refused drivers

None of these appears anywhere under `test/` except in the audit file
that bans them. Each is listed with what it hides, so a contributor can
look a pattern up:

| refused | hides |
| ------- | ----- |
| `box.space` | lock state read behind the API, schema rows included |
| `require('dlm.core')` | a module that is not the published surface |
| `require('dlm.metrics')` | a module that is not the published surface |
| `require('dlm.version')` | the published version read from inside it |
| `rawset(` | process state replaced to reach a branch |
| `rawget(box` | process state saved in order to be replaced |
| `package.loaded` | module identity replaced |
| `package.loaders` | module identity replaced |
| `row_present` | a stored row standing in for an answer |
| `row_of` | a stored row standing in for an answer |
| `lease_deadline` | the clock a row carries standing in for a verdict |
| `dead_prefix_is_clear` | an index read standing in for a verdict |
| `wait_row_present` | a stored row standing in for an answer |
| `wait_row_gone` | a stored row standing in for an answer |
| `surface_state` | schema introspection standing in for an answer |
| `stored_functions` | schema introspection standing in for an answer |
| `space_stub` | a fake space answering for the engine |
| `expiry_space_stub` | a fake space answering for the engine |
| `data_holds` | a byte pattern standing in for an answer |
| `registration_passes` | an INFO line standing in for an answer |
| `count_log_lines` | an INFO line standing in for an answer |
| `dlm role applied` | an INFO line standing in for an answer |
| `dlm role validated` | an INFO line standing in for an answer |
| `dlm role stopped` | an INFO line standing in for an answer |
| `schema and functions come by replication` | an INFO line standing in for an answer |
| `os.execute` | a shell command doing what a test should drive |
| `io.popen` | a shell command doing what a test should drive |
| `.xlog` | a data file read in place of an answer |
| `.snap` | a data file read in place of an answer |
| `watcher_rule` | a hole in the public surface kept for the suite |
| `install_gc_hook` | a hole in the public surface kept for the suite |

`fixture.count_lines` over captured boot output, `srv:grep_log` for a
core line (a boot the core itself refused), and the README example
extraction stay allowed: they observe the applier and the docs, not dlm
state. Production code keeps no test-only export: `require('roles.dlm')`
carries `validate`, `apply`, `on_event`, `stop`, and `require('dlm')`
carries `_VERSION`, `init`, `free`, `acquire`, `release`,
`iterate_expired`.

### Shape: arrange, act, assert

- Arrange puts the case's starting state in place, through the published
  API where the state is lock state (a held lease is an Arrange, not a
  verdict) or through the cluster config where it is a deployment fact.
  Arrange holds no assertion: an Arrange that does not hold fails the
  test as an error, not as a failed expectation.
- Act is the one published operation whose verdict the case is about.
  When the case is inherently about a set, a race Act (drive N
  competing calls, collect the answers) or a sampling Act (poll a
  published instrument inside a bounded window, collect the samples) is
  the named shape. Both collect; neither asserts.
- Assert states the expectation, reading only what the Act collected. A
  helper may bundle the two halves of one published pair (`type` plus
  `code`) into one assertion.

Group hooks carry the Arrange that is the same for every test of the
group — boot the documented example, connect the CALLer, find the RW
instance — so a test body reads as Act then Assert, and states between
one and three expectations at its own indentation level. No assertion
sits inside a loop: a loop is an Act.

### One case per test

A test function states one expectation about one case. A matrix of
cases — the argument contract is one — is a case table plus a generator
that registers one named test function per row:

```lua
local REJECTS = {
    {name = 'ttl_below_floor', what = 'a ttl under one second', args = {'k', 0}},
}

-- Each row of REJECTS is one test: test_acquire_rejects_<row> checks
-- that dlm.acquire answers DLM_ILLEGAL_PARAMS for it.
for _, c in ipairs(REJECTS) do
    g['test_acquire_rejects_' .. c.name] = function()
        contract.assert_illegal(dlm.acquire, unpack(c.args, 1, c.argc))
    end
end
```

luatest collects a generated name exactly like a written one. Its own
parametrized groups are not used: they carry the case in the group name,
and the case belongs in the test name.

### Names and comments

- `test_<subject>_<expectation>`, lowercase, one clause. `_and_` may not
  appear in a test name: two clauses are two cases. A name with two verb
  phrases is two cases even without the `_and_`. Case-row names follow
  the same shape, and group names stay unique per file.
- Helpers read as what they return: `acquire_verdict`, `gauge_value`,
  `task_stats`, `call_error`.
- Every test is introduced by a comment naming it:
  `-- test_<name> checks that <one clause>.` A generated family carries
  one comment naming its prefix and what each case checks. Every test
  file starts with a `--- ` header saying what the suite pins and at
  which level.
- No step narration, no comment retelling the line below it, no
  reference to a spec file or a section number: those are retired and the
  reference becomes a lie. Where a pin is subtle, the name and the
  assertion message carry it.

### Levels and file names

- `test/unit/` runs no box. It reaches the whole argument contract —
  the exported `acquire` and `release` validate before any storage
  access, so an out-of-contract argument is refused with no box at all —
  the module and role entry shapes, the published error contract and its
  audits, and the metrics dependency boundary through the stand-in.
- `test/integration/` boots a real cluster and owns everything that
  needs an engine: verdicts, tokens, expiry, patience, replication,
  failover, garbage collection, the metrics catalog.

Pick the cheapest level that reaches the contract through a published
driver. A unit file is named after the published entry set it pins
(`dlm_acquire_test.lua` for the exported `acquire`); an integration file
after the deployment or surface it boots (`replicaset_test.lua`). One
unit file may be named after a published cross-module contract no single
module owns (`metrics_degradation_test.lua`, `suite_audit_test.lua`).
Each level has one fixture holding what more than one suite needs:
`test/unit/contract_fixture.lua` for the unit assertion shapes,
`test/integration/cluster_fixture.lua` for the cluster lifecycle, the
deployment probes and the published-surface assertions. A new suite uses
them rather than copying a helper, and no helper is written twice.

### Isolation

Lock names are unique per test; a test releases through the API what it
took; waiting goes through `fixture.wait_until` on a published
instrument rather than a bare `fiber.sleep` standing in for a condition.
Integration suites add no cluster boot beyond the one a replaced pin
needs: moving a pin from a probe to a boot costs seconds, and the wall
time has to stay proportional to the number of cases.

### The harness contract

- Integration tests must exercise the installed rock, not the source
  tree. Every new integration test keeps the harness contract:
  `cluster:new(config, {setsearchroot = false}, {dir = <absolute dir
  under the repo root>})`. luatest injects `package.setsearchroot()`
  with its own launch directory by default, so without the contract an
  instance loads the modules from the source tree and the installed copy
  is never tested.
- `role_boot_test.lua` pins the source of the loaded role to
  `.rocks/share/tarantool/`. Negative control: with the contract in
  place, moving the installed `roles/dlm.lua` away must make the boot
  fail.
- CALL access is part of what integration tests verify: the service
  never creates users, roles or grants, so a test's CALLer account gets
  its EXECUTE on the stored procedures from the cluster config
  (`credentials.users.<name>.privileges`).
- The example-booted fixtures parse the documented configurations
  instead of restating them: `test/integration/cluster_fixture.lua`
  scans README.md for the fenced YAML block naming instance `solo`
  (the single-node example), for the fenced YAML block declaring
  exactly three instances and no `roles.expirationd` task (the plain
  replicaset), and for the fenced YAML block carrying a
  `roles.expirationd` task in `roles_cfg` (the garbage-collection
  pairing); each selector must match exactly one block. The fixture
  appends luatest's own superuser to the decoded config (the
  documented examples declare no superuser and the harness consoles
  instances through eval), and `single_node_test.lua`,
  `replicaset_test.lua` and `expirationd_test.lua` boot their block
  unchanged, except that the `dlm_single_node_no_election` group of
  `single_node_test.lua` boots the single-node block with
  `replication.failover` removed as the negative control. Editing any
  of the three README blocks is a change to the tested configuration,
  and editing the pairing's task declaration moves a block between
  the suites' selectors, because the task is the marker that tells
  the two three-instance blocks apart. Each documented example
  declares its own listen URIs (the single-node block `3301`, the
  replicaset block `3311..3313`, the pairing block `3321..3323`):
  ports are host-global and every cluster boots through one fixture,
  so a copied port range would make two examples fight over a port.
  `role_boot_test.lua` boots a config of its own rather than an
  example, and names `3331` and `3341` for the same reason.
- An example-booted suite carries no test-only tuning: no
  `election_timeout`, `synchro_quorum` or `synchro_timeout` override
  belongs in a README block, and `single_node_test.lua`,
  `replicaset_test.lua` and `expirationd_test.lua` wait a failover
  out through `fixture.wait_until` on the example's defaults. In
  those suites an instance that has to die is killed with `kill(9)`,
  not stopped, so a clean leadership handover cannot stand in for the
  failure being pinned. A failover pin reads writability off
  `box.info.ro`: `box.info.synchro.queue.owner` keeps naming the old
  owner while an instance is a follower.
- The GC pairing suite (`expirationd_test.lua`) boots the README
  pairing with both roles and measures against the task's own
  `full_scan_delay` and the election defaults: it waits sweeps and an
  election out rather than shortening them, never drives the
  collector beyond reading its statistics, pins that a sweep never
  deletes a held lease, and leaves `is_master_only` unset so a
  promoted master collects without a config reload.
- The metrics suites (`test/unit/metrics_degradation_test.lua`,
  `test/integration/metrics_test.lua`) pin each module state in their
  own group: the unit group stands in for the module through the loader
  — a refused lookup, a version below the 1.4.0 label floor, an
  unreadable or refusing version, a working labeled module — because a
  loaded module stays loaded for the process; the integration group
  reads the label support off the module an instance actually loaded,
  through its own `_VERSION`, never off the Tarantool release.
- The catalog's names, kinds, help strings and declared label set are
  the published contract the metrics suites pin; README's Metrics
  table is its operator-facing form and the `dlm_metrics_readme`
  group asserts README still names every entry and states the
  caveats. Changing the catalog means changing README in the same PR.
- A dlm error kind publishes its pair in one place: the kind tables of
  `dlm/errors.lua`, built from one module-level code base plus an
  append-only position, so a kind added there is namespaced by
  construction. A test that expects a dlm answer reads both halves from
  the module (`errors.IN_USE.type`) rather than writing a `type` string
  or a code down as a literal, and `test/unit/dlm_errors_test.lua`
  sweeps every Lua source under `dlm/` and `test/` for one that does.
  That file also audits both halves against the `box.error` registry of
  the running Tarantool: a build that ever claims a `DLM_*` name or
  dlm's code range fails the suite instead of quietly blurring a core
  refusal and a dlm verdict.
- The role registers only on entering read-write (apply() defers on a
  follower, the `box.status` watcher registers a promoted one). A
  surface dropped while the instance stays read-write stays dropped: a
  test that drops the space or the procedures must not see the role
  rebuild it, and the `dlm_deferred_registration` group of
  `test/integration/wire_test.lua` pins that rule.
- A new file under `dlm/` or `roles/` requires a matching
  `build.install.lua` entry in the rockspec in the same commit,
  otherwise it is not installed.

### What no published driver reaches

Each entry is a branch of the implementation the suite cannot drive
through the surface above. The effect pin named with it is what the
suite asserts instead, and the gap stays visible rather than inferred:

- the conflict re-run: the single re-run of a conflict-aborted write,
  and a second identical abort reaching the caller as the core's error,
  need an MVCC abort at a chosen instant. Effect pins: the blind-race
  and concurrent-waiter pins answer exactly one grant per race.
- the wake-up rule: `wake_at` picking the earliest of tick, deadline and
  lease death is internal arithmetic. Effect pins: a waiter wakes on an
  expiry without a release, and a waited conflict is answered inside the
  band its own patience implies.
- the `is_sync` declaration of the lock space, a schema fact. Effect
  pins: lock state survives an abrupt restart of the single node and an
  RW failover of the replicaset.
- the expiry index shape (non-unique TREE over `expires_at`), a schema
  fact. Effect pin: a pass decides the dead rows only, counted by the
  task itself.
- the core's order of role calls (validate before apply), which is the
  core's contract, not dlm's. Effect pin: a refused entry leaves nothing
  installed.
- `acquired_at`: the column is stamped and kept across a refresh; no
  published answer, metric or README table entry exposes it, and it
  stays untested.
- the labeled error counter against a labeling module: the end-to-end
  labeled series appears only on a build whose module declares labels.
  Running `make test-integration` on a 3.6-era binary is how that branch
  is seen; the suite adapts to the module an instance actually loads.
- the storage-backed accounting points under a broken module: the
  stand-in groups reach the error-accounting point through an argument
  refusal; a `granted`, `refreshed`, `released` or `expired` bump cannot
  be driven with no box, and the metrics module of a booted instance
  cannot be broken. Effect pins: the four counters driven on the wire in
  `dlm_metrics`.
- the per-mutation transaction options: which options `transact` hands to
  `box.begin` is visible only from inside the transaction machinery. The
  pair stays documented where it is set, in the `transact` comment of
  `dlm/core.lua`, and no test re-asserts it. Effect pins: the MVCC engine
  those options need is on in every booted example (a deployment probe),
  and a lock answer survives an RW failover and an abrupt restart, which
  is what the sync flag buys.

## Repository layout

```text
dlm-scm-1.rockspec    the dlm library and the roles.dlm role, one rock
Makefile              the four test gates above
.luacheckrc           std=tarantool, 120 columns
dlm/                  library (init, core, errors, metrics, version)
roles/                application role (roles/dlm.lua)
test/unit/            pure-Lua luatest, no box
test/integration/     luatest.cluster boot tests against the installed rock
README.md             user-facing documentation
CONTRIBUTING.md       this file, developer-facing documentation
```

Public documentation is these two files only: user-facing changes go
to README.md, developer-facing ones here.
