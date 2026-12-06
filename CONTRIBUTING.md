# Contributing to dlm

Developer-facing guide: toolchain, test gates and repository conventions.
For the user-facing description and installation see README.md.

## Contents

- [Toolchain](#toolchain)
- [Test gates](#test-gates)
- [Writing tests](#writing-tests)
- [Changelog](#changelog)
- [Repository layout](#repository-layout)

## Toolchain

The module requires Tarantool 3.3.1 or newer (CE or EE) and `tt` 2.10 or
newer. All commands run from the repository root.

## Test gates

```sh
make deps             # Installs the rock and the pinned test rocks.
make lint             # Runs luacheck over the whole tree.
make test             # Runs luatest over test/unit.
make test-integration # Runs luatest over test/integration.
make coverage         # Both suites under luacov, gated at MIN_COVERAGE.
```

`make deps` pins luatest 1.4.5, luacheck 0.26.0, expirationd 1.7.0 and
luacov 0.13.0. DLM depends on neither expirationd nor the metrics module:
expirationd is installed for the GC suite, which boots the expirationd role
beside `roles.dlm`. No metrics rock is installed: the binary carries the
module and the suites adapt to an instance's own copy.

Every PR must pass all five; the GitHub Actions workflows run them on every
push and pull request.

`make coverage` needs tarantool on PATH and fails below the `MIN_COVERAGE`
floor (90 by default); the annotated per-line report lands in
`luacov.report.out`.

## Writing tests

Two rules hold every test in this tree:

- a test drives only the published surface of dlm — the `dlm` module
  exports, the two stored procedures, `dlm.errors`, the role entries, the
  metrics catalog, the expirationd hook — never an internal module, a
  stored row or a log line standing in for an answer;
- a test reads as arrange, act, assert: Arrange puts the starting state in
  place and asserts nothing, Act is the one published operation the case
  is about (a race or a poll is still one Act — it collects, never
  asserts), Assert states the expectation, both halves of a published pair
  (`type` plus `code`) bundled into one assertion.

One test covers one case. The name states the case —
`test_<subject>_<expectation>`, lowercase, one clause, no `_and_` — and
the comment above the test names it:
`-- test_<name> checks that <one clause>.` A matrix of cases is a case
table plus a generator registering one named test per row (see
`test/unit/dlm_acquire_test.lua`). Every test file starts with a `--- `
header saying what it pins and at which level: `test/unit/` runs no box,
`test/integration/` boots a real cluster — pick the cheapest level that
reaches the contract, and name the file after what it pins. Integration
tests exercise the installed rock, not the source tree, and drive the
shared fixture `test/integration/cluster_fixture.lua`; the README.md
fenced blocks are the tested configurations.

Keep tests isolated: lock names are unique per test, a test releases
through the API what it took, and waiting goes through
`fixture.wait_until` on a published instrument rather than a bare
`fiber.sleep`.

The refused patterns and their exemptions live in the `BANNED` list inside
`test/unit/suite_audit_test.lua`, which enforces the mechanical part of
these rules across `test/`: a broken rule is refused by the suite, not
argued in review.

## Changelog

CHANGELOG.md follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/). A user-facing
change gets one bullet in `[Unreleased]`, written in the words a reader of
README.md needs and naming the public names it publishes, so the two files
cannot drift apart. Internal refactors, CI and test churn get none; nothing
but a deliberate correction edits a released section.

## Repository layout

```text
dlm/                  library (init, core, errors, metrics, version)
roles/                application role (roles/dlm.lua)
test/unit/            pure-Lua luatest, no box
test/integration/     boots a real tt cluster over the installed rock
test/coverage/        the luacov gate behind make coverage
```

A new file under `dlm/` or `roles/` needs a matching `build.install.lua`
entry in the rockspec in the same commit, or it is not installed.

A release adds its `dlm-<version>-1.rockspec` to the root and its
release tag carries it; the release rockspecs of the older versions stay
in the root forever — the rockspec matrix and the static rocks server
enumerate the root, so a dropped file drops the version. The
rocks-server workflow publishes every rockspec of the tagged commit to
the `gh-pages` branch, and GitHub Pages serves that branch as the rocks
server.
