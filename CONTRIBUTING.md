# Contributing to dlm

Developer-facing guide: toolchain, test gates and repository conventions.
For the user-facing description and installation see README.md.

## Contents

- [Toolchain](#toolchain)
- [Test gates](#test-gates)
- [Writing tests](#writing-tests)
  - [What a test may drive](#what-a-test-may-drive)
  - [What a test may not reach for](#what-a-test-may-not-reach-for)
  - [Shape: arrange, act, assert](#shape-arrange-act-assert)
  - [One case per test](#one-case-per-test)
  - [Names and comments](#names-and-comments)
  - [Levels and file names](#levels-and-file-names)
  - [Isolation](#isolation)
  - [The harness contract](#the-harness-contract)
  - [What no published driver reaches](#what-no-published-driver-reaches)
- [Changelog](#changelog)
- [Repository layout](#repository-layout)

## Toolchain

The module requires Tarantool 3.3.1 or newer (CE or EE) and `tt`. All
commands run from the repository root.

## Test gates

```sh
make deps             # tt rocks make + pinned test rocks
make lint             # luacheck over the whole tree
make test             # luatest over test/unit
make test-integration # luatest over test/integration
```

`make deps` pins luatest 1.4.5, luacheck 0.26.0 and expirationd 1.7.0. DLM
depends on neither expirationd nor the metrics module: expirationd is
installed for the GC suite, which boots the expirationd role beside
`roles.dlm`. No metrics rock is installed: the binary carries the module and
the suites adapt to an instance's own copy.

Every PR must pass all four. The `lint`, `unit` and `integration` workflows on
GitHub Actions run them for every push and pull request, in the official
`tarantool/tarantool` images, over a Tarantool matrix of the rockspec floor
(3.3.1) and the newest stable minor (3.9). `lint` runs on the newest cell
only, `unit` and `integration` on both, and adds one check no Make target
runs: `tt rocks lint dlm-scm-1.rockspec`.

## Writing tests

Four rules, and the rest of this section is how they are held:

- a test drives only the published surface of dlm;
- every test reads as arrange, act, assert;
- every test covers one case, and its name says the case;
- keep the suite simple and obvious.

`test/unit/suite_audit_test.lua` enforces the mechanical part of these rules
across `test/`: a broken rule is refused by the suite, not argued in review.

### What a test may drive

An assertion about a verdict, an answer shape or lock state uses one of:

| driver | reached by | what it answers |
| ------ | ---------- | --------------- |
| `require('dlm')` exports | in-process Lua, host or instance | the six exports' own answers, in dlm's error kinds |
| `dlm.acquire`, `dlm.release` | net.box `CALL` over IPROTO | the wire shape of every verdict, pairs intact |
| `require('dlm.errors')` | host Lua | the published kind pairs and `errors.is` |
| `require('roles.dlm')` entries | host Lua (`validate`), instance (`apply`) | the role's accept and refuse of a config entry |
| the metrics catalog | `require('metrics')` collectors | which entries dlm registered and what they observed |
| the GC hook in an expirationd task | the documented task, plus `require('expirationd').stats` | what a pass decided |
| `dlm.iterate_expired` | in-process call with the documented task or space argument | the rows a pass hands over |

Row presence and count come from the published instruments for them — the
`dlm_locks_stored` gauge, the `dlm_locks_expired_total` counter,
expirationd's task stats — and what a row holds from the fencing verdicts.
A probe may describe where an instance stands, never what dlm stored.

One group may stand in for the optional `metrics` dependency at the loader
level: no booted Tarantool can be made to lack its built-in module, while
that optionality is a published contract.
`test/unit/metrics_degradation_test.lua` is the tree's only stand-in: it
substitutes no other module, fabricates no dlm answer, and asserts dlm's own
answer plus the stand-in's own ledger.

### What a test may not reach for

The refused patterns, each with what it hides, are the `BANNED` list inside
`test/unit/suite_audit_test.lua`: one source of truth, refusing all of `test/`
and naming its own exemptions beside the patterns. Production code keeps no
test-only export: the role entries and the six dlm exports, and nothing else.

### Shape: arrange, act, assert

- Arrange puts the starting state in place, through the published API where
  it is lock state (a held lease is an Arrange, not a verdict) or the cluster
  config where it is a deployment fact, and holds no assertion: a failing
  Arrange is an error, not a wrong verdict.
- Act is the one published operation the case is about; a case about a set
  names a race Act (N competing calls, collect) or a sampling Act (poll a
  published instrument in a window, collect). Both collect, neither asserts.
- Assert states the expectation from what the Act collected and may bundle
  the halves of one published pair (`type` plus `code`) into one assertion; a
  test expects a dlm answer by reading both halves from `dlm.errors`.
- Group hooks carry the Arrange common to the group, so a body reads as Act
  then Assert and holds one to three expectations at its own indentation. No
  assertion sits inside a loop: a loop is an Act.

### One case per test

A test function states one expectation about one case. A matrix of cases — the
argument contract is one — is a case table plus a generator registering one
named test per row, the pattern `test/unit/dlm_acquire_test.lua` carries.
luatest collects a generated name like a written one; its parametrized groups
are not used: the case belongs in the test name, not the group name.

### Names and comments

- `test_<subject>_<expectation>`, lowercase, one clause: `_and_` may not
  appear in a test name, and two verb phrases are two cases without it too.
  Case-row names follow the same shape, group names unique per file.
- Helpers read as what they return: `acquire_verdict`, `gauge_value`.
- Every test is introduced by a comment naming it:
  `-- test_<name> checks that <one clause>.` A generated family carries one
  comment naming its prefix and what each case checks, and every test file
  starts with a `--- ` header saying what it pins and at which level.
- No step narration, no comment retelling the line below it, and no reference
  to a retired spec or section number: that reference becomes a lie.

### Levels and file names

- `test/unit/` runs no box: the whole argument contract (the exported
  `acquire` and `release` validate before any storage access), the module and
  role entry shapes, the error contract and its audits, and the metrics
  boundary through the stand-in.
- `test/integration/` boots a real cluster and owns everything needing an
  engine: verdicts, tokens, expiry, patience, replication, failover, garbage
  collection, the metrics catalog.
- Pick the cheapest level reaching the contract through a published driver. A
  unit file is named after the entry set or cross-module contract it pins, an
  integration file after the deployment it boots. Each level has one fixture
  for what more than one suite needs, and no helper is written twice.

### Isolation

Lock names are unique per test; a test releases through the API what it
took; waiting goes through `fixture.wait_until` on a published
instrument rather than a bare `fiber.sleep` standing in for a condition.
Integration suites add no cluster boot beyond the one a replaced pin
needs: moving a pin from a probe to a boot costs seconds, and the wall
time has to stay proportional to the number of cases.

### The harness contract

- Integration tests exercise the installed rock, not the source tree, so every
  new integration test keeps the harness contract
  `cluster:new(config, {setsearchroot = false}, {dir = <absolute dir under the
  repo root>})`: luatest otherwise injects its own launch directory.
- The README.md fenced blocks are the tested configurations:
  `test/integration/cluster_fixture.lua` selects the documented examples and
  appends the harness superuser, changing nothing else, so editing a block
  changes what the suites boot. Each example declares its own listen ports.
- Every integration suite drives the cluster fixture rather than carrying its
  own boot or wire helpers. CALL access is itself a pin: the service creates
  no users, roles or grants, so a CALLer's EXECUTE comes from the config.
- An example-booted suite carries no test-only tuning: no election or
  synchronous-replication override belongs in a README block, and a failover is
  waited out on the example's own defaults. An instance that has to die is
  killed with `kill(9)`, not stopped, so a clean handover cannot stand in.
- The metrics suites pin each module state in their own group, because a loaded
  module stays loaded for the process: the unit group stands in through the
  loader, the integration group reads label support off the module an instance
  loaded, through its own `_VERSION`. The catalog and README's Metrics table
  are one contract: change them in the same PR.
- A new file under `dlm/` or `roles/` needs a matching `build.install.lua`
  entry in the rockspec in the same commit, or it is not installed.

### What no published driver reaches

Each entry names a branch the suite cannot drive and the effect pin for it:

- the conflict re-run, needing an MVCC abort at a chosen instant. Effect pins:
  the blind-race and concurrent-waiter pins answer one grant per race.
- the wake-up rule, `wake_at` arithmetic over tick, deadline and lease death.
  Effect pins: a waiter wakes on an expiry, a waited conflict at its patience.
- the `is_sync` declaration of the lock space, a schema fact. Effect pins: lock
  state survives an abrupt restart and an RW failover.
- the expiry index shape, a schema fact. Effect pin: a pass decides the dead
  rows only, counted by the task itself.
- the core's order of role calls, the core's contract. Effect pin: a refused
  entry leaves nothing installed.
- `acquired_at`: the column is stamped and kept across a refresh; no published
  answer, metric or README table entry exposes it, and it stays untested.
- the labeled error counter against a labeling module: its series appears only
  on a build declaring labels, and `make test-integration` on a 3.6-era binary
  is how that branch is seen.
- the storage-backed accounting points under a broken module: no box to drive
  them, and a booted instance's module cannot be broken. Effect pins: the four
  counters driven on the wire in `dlm_metrics`.
- the per-mutation transaction options, visible only inside the transaction
  machinery and documented in the `transact` comment of `dlm/core.lua`. Effect
  pins: MVCC is on in every example, a lock answer survives a failover.

## Changelog

CHANGELOG.md is the release history a user reads. It follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); the rules below are
what this repository adds to that format:

- A user-facing change gets one bullet in `[Unreleased]`, written by the docs
  PR that publishes it: one bullet per notable change, in the words a reader
  of README.md needs, naming the public names it publishes so the two files
  cannot drift apart. Internal refactors, CI and test churn get none.
- A dated release section opens with a brief lead paragraph above its first
  group, a couple of sentences on what the release gives a user: the bullets
  carry the detail and the paragraph retells none of them. The open section
  carries none, since it is the release step that writes it.
- Nothing but a deliberate correction edits a released section.
- A release renames `[Unreleased]` into the section named after the new
  `dlm/version.lua` value, gives it the date its PR merged in ISO 8601
  `YYYY-MM-DD`, opens a fresh empty `[Unreleased]` and adds the footnote
  links. Tagging that commit stays a human action.
- The changelog names no spec, ADR, issue, pull request or commit, and never
  links the private tracker: it is a curated list, not a commit log.

## Repository layout

```text
dlm-scm-1.rockspec    the dlm library and the roles.dlm role, one rock
Makefile              the four test gates above
.github/workflows/    one gate workflow per file, over the matrix above
.luacheckrc           std=tarantool, 120 columns
dlm/                  library (init, core, errors, metrics, version)
roles/                application role (roles/dlm.lua)
test/unit/            pure-Lua luatest, no box
test/integration/     luatest.cluster boot tests against the installed rock
README.md             user-facing documentation
CONTRIBUTING.md       this file, developer-facing documentation
CHANGELOG.md          the release history a user reads
```

Public documentation is these three files: user-facing changes go to
README.md and to CHANGELOG.md, developer-facing ones here.
