# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added

- The `dlm` rock publishes on a static rocks server of its own, the
  repository's GitHub Pages: `tt rocks install dlm 0.1.0
  --server=https://oleg-jukovec.github.io/dlm/` installs a release
  through the rockspec that release tag carries.

## [0.1.0] - 2026-12-04

The first release: DLM gives a Tarantool 3 cluster a lock service that
applications reach with no DLM code of their own, and coordinates
exclusive access to named resources through it.

### Added

- The `dlm.acquire` and `dlm.release` stored procedures: `dlm.acquire`
  takes a named lock for a `ttl` lease and answers the token that holds
  it, `dlm.release` deletes the lock when the token it is given is the
  one holding it.
- Token fencing: a caller brings its own token or lets DLM mint a UUID,
  and acquiring again with the token that holds the lock extends its
  lease.
- Waiting decided by the server: an `acquire` carrying `opts.timeout`
  repeats its own decision until the lock frees, its lease dies or the
  patience runs out. The wait queues nobody and promises no fairness.
- The single application role `roles.dlm`: it creates the replicated
  `dlm_locks` space, registers both procedures on the elected
  read-write master, installs the garbage-collection hook, and refuses
  any configuration parameter.
- The `dlm` Lua module for code running inside a cluster instance:
  `init`, `free`, `acquire`, `release`, `iterate_expired`,
  `collect_expired` and `_VERSION`. Requiring it runs no box.cfg,
  starts nothing and sets no global.
- Six error kinds that keep their `type` and `code` across IPROTO, in
  the `0x444C4D` base: `DLM_ILLEGAL_PARAMS`, `DLM_IN_USE`,
  `DLM_NOT_FOUND`, `DLM_STALE_TOKEN`, `DLM_NOT_INITIALIZED` and
  `DLM_READ_ONLY`.
- Six metrics in the Tarantool `metrics` registry: `dlm_locks_stored`,
  `dlm_locks_granted_total`, `dlm_locks_refreshed_total`,
  `dlm_locks_released_total` and `dlm_locks_expired_total` need only
  the module Tarantool bundles; `dlm_errors_total` also needs it to
  declare collector labels (live from Tarantool 3.6.1).
- Collection of expired lock rows through `dlm.iterate_expired`, meant
  for a GC task such as expirationd: a pass costs the dead rows, not
  the whole space.
- The deployment floor: Tarantool 3.3.1 or newer, an elected
  read-write master (`replication.failover: election`) and the MVCC
  engine (`use_mvcc_engine: true`).

[Unreleased]: https://github.com/oleg-jukovec/dlm/compare/0.1.0...HEAD
[0.1.0]: https://github.com/oleg-jukovec/dlm/releases/tag/0.1.0
