# Contributing to dlm

Developer-facing guide: toolchain, test gates and repository
conventions. For the user-facing description and installation see
README.md.

## Toolchain

The module requires Tarantool 3.3.1 or newer (CE or EE) and `tt`.
All commands run from the repository root.

## Test gates

```sh
make deps             # tt rocks make + pinned luatest 1.4.5, luacheck 0.26.0
make lint             # luacheck over the whole tree
make test             # luatest over test/unit
make test-integration # luatest over test/integration
```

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
  scans README.md for the fenced YAML block naming instance `solo` (one
  instance) and for the fenced YAML block declaring exactly three
  instances, appends luatest's own superuser to the decoded config (the
  documented examples declare no superuser and the harness consoles
  instances through eval), `single_node_test.lua` and
  `replicaset_test.lua` boot their block unchanged, and the
  `dlm_single_node_no_election` group of `wire_test.lua` boots the
  single-node block with `replication.failover` removed as the negative
  control. Editing either README block is a change to the tested
  configuration. Each documented example declares its own listen URIs
  (the single-node block `3301`, the replicaset block `3311..3313`):
  ports are host-global and every cluster boots through one fixture,
  so a copied port range would make two examples fight over a port.
- An example-booted suite carries no test-only tuning: no
  `election_timeout`, `synchro_quorum` or `synchro_timeout` override
  belongs in a README block, and `single_node_test.lua` and
  `replicaset_test.lua` wait a failover out through `fixture.wait_until`
  on the example's defaults. In those suites an instance that has to die
  is killed with `kill(9)`, not stopped, so a clean leadership handover
  cannot stand in for the failure being pinned. A failover pin reads
  writability off `box.info.ro`: `box.info.synchro.queue.owner` keeps
  naming the old owner while an instance is a follower.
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
dlm/                  library (init, core, errors, version)
roles/                application role (roles/dlm.lua)
test/unit/            pure-Lua luatest, no box
test/integration/     luatest.cluster boot tests against the installed rock
README.md             user-facing documentation
CONTRIBUTING.md       this file, developer-facing documentation
```

Public documentation is these two files only: user-facing changes go
to README.md, developer-facing ones here.
