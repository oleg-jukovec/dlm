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

## Tests

- luatest discovers `*_test.lua`; file names mirror the unit they
  cover (`dlm_test.lua`, `roles_dlm_test.lua`, `role_boot_test.lua`)
  and group names are unique per file.
- Unit tests (`test/unit`) are pure Lua, without `box.cfg`, and
  resolve `dlm` and `roles.dlm` from the source tree with the
  repository root as the working directory.
- Integration tests (`test/integration`) boot real Tarantool 3
  instances with `luatest.cluster` and must exercise the installed
  rock, not the source tree. Every new integration test keeps the
  harness contract:
  `cluster:new(config, {setsearchroot = false}, {dir = <absolute dir
  under the repo root>})`. luatest injects `package.setsearchroot()`
  with its own launch directory by default, so without the contract an
  instance loads the modules from the source tree and the installed
  copy is never tested.
- `role_boot_test.lua` pins the source of the loaded role to
  `.rocks/share/tarantool/`. Negative control: with the contract in
  place, moving the installed `roles/dlm.lua` away must make the boot
  fail.
- CALL access is part of what integration tests verify: the service
  never creates users, roles or grants, so a test's CALLer account
  gets its EXECUTE on the stored procedures from the cluster config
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
  unchanged, while the `dlm_single_node_no_election` group of
  `wire_test.lua` boots the single-node block with
  `replication.failover` removed as the negative control. Editing any
  of the three README blocks is a change to the tested configuration,
  and editing the pairing's task declaration moves a block between
  the suites' selectors, because the task is the marker that tells
  the two three-instance blocks apart. Each documented example
  declares its own listen URIs (the single-node block `3301`, the
  replicaset block `3311..3313`, the pairing block `3321..3323`):
  ports are host-global and every cluster boots through one fixture,
  so a copied port range would make two examples fight over a port.
- An example-booted suite carries no test-only tuning: no
  `election_timeout`, `synchro_quorum` or `synchro_timeout` override
  belongs in a README block, and `single_node_test.lua`,
  `replicaset_test.lua` and `expirationd_test.lua` wait a failover
  out through `fixture.wait_until` on the example's defaults. In
  those suites an instance that has to die is killed with `kill(9)`,
  not stopped, so a clean leadership handover
  cannot stand in for the failure being pinned. A failover pin reads
  writability off `box.info.ro`: `box.info.synchro.queue.owner` keeps
  naming the old owner while an instance is a follower.
- The GC pairing suite (`expirationd_test.lua`) boots the README
  pairing with both roles and measures against the task's own
  `full_scan_delay` and the election defaults: it waits sweeps and an
  election out rather than shortening them, never drives the
  collector beyond reading its statistics, pins that a sweep never
  deletes a held lease, and leaves `is_master_only` unset so a
  promoted master collects without a config reload.
- The metrics suites (`test/unit/dlm_metrics_test.lua`,
  `test/integration/metrics_test.lua`) pin each module state in its
  own group: the unit suite fakes the module through the loader — a
  refused lookup, a version below the 1.4.0 label floor, an
  unreadable or refusing version, a working labeled module — because
  a loaded module stays loaded for the process; the group that uses
  the build's real module skips where the binary ships none. Label
  support is read from the module's own `_VERSION`, never from the
  Tarantool release, so the faked groups pin their entry sets on
  every build.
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
- The transaction options every mutation opens with are an invariant
  pinned on both sides and they move together. `transact` in
  `dlm/core.lua` is the only `box.begin` call site: the unit suite's
  stub records the options of every begin it lets through, and
  `test_a_conflict_aborted_attempt_re_runs_into_a_grant` asserts
  they are `txn_isolation = READ_CONFIRMED` and `is_sync = true`.
  The engine those options need is asserted on the booted examples:
  `single_node_test.lua` on its one instance, `replicaset_test.lua`
  on all three, the expirationd scratch cluster on the instance it
  keeps. The option is inert without the engine: it alone separates
  written from confirmed state and is the only thing that aborts a
  clash of two transactions deciding on one lock row. Surviving an
  RW failover is the sync flag's job, not the isolation level's. The
  rationale sits in the `transact` comment.
- Integration suites build on that same module: it holds the repository
  root, the cluster lifecycle (`setsearchroot = false`, a directory
  under the repository), and the net.box probes that pin a wire answer.
  A new suite uses it rather than copying the helpers.
- The role registers only on entering read-write (apply() defers on a
  follower, the `box.status` watcher registers a promoted one). A
  surface dropped while the instance stays read-write stays dropped:
  a test that drops the space or the procedures must not see the role
  rebuild it, and `roles_dlm_test.lua` pins that rule.
- A new file under `dlm/` or `roles/` requires a matching
  `build.install.lua` entry in the rockspec in the same commit,
  otherwise it is not installed.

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
