# DLM - Distributed Lock Manager for Tarantool 3

![coverage](https://raw.githubusercontent.com/oleg-jukovec/dlm/badge/coverage.svg)
![lint](https://github.com/oleg-jukovec/dlm/actions/workflows/lint.yml/badge.svg)
![unit](https://github.com/oleg-jukovec/dlm/actions/workflows/unit.yml/badge.svg)
![integration](https://github.com/oleg-jukovec/dlm/actions/workflows/integration.yml/badge.svg)
![rockspec](https://github.com/oleg-jukovec/dlm/actions/workflows/rockspec.yml/badge.svg)

DLM is a distributed lock manager for Tarantool 3: you run a Tarantool 3
cluster with the dlm role, and your applications use that cluster to
coordinate exclusive access to named resources. An application is any
IPROTO client on any host: it carries no DLM code of its own and reaches
the lock service with a plain CALL on two stored procedures, gated by
the execute grant. `dlm.acquire` takes a named lock for a timed lease
and answers the token that now holds it; `dlm.release` deletes the lock
when the token matches the one that holds it.

The cluster keeps the lock state itself — one row per name, written
synchronously by the elected read-write master and replicated to every
instance — so a lock is exclusive across the whole cluster and survives
a failover, and no external coordination service is required.

Code running inside a cluster instance reaches the same locks through
the `dlm` Lua module instead.

```mermaid
flowchart LR
    appA["Application A<br/>(any IPROTO client)"]
    appB["Application B<br/>(any IPROTO client)"]
    inside["Code inside the cluster<br/>require('dlm')"]
    subgraph cluster["Tarantool 3 cluster, roles: [roles.dlm]"]
        master["Read-write master<br/>elected: the only writer"]
        follower1["Follower"]
        follower2["Follower"]
        locks[("dlm_locks<br/>one replicated row per name:<br/>token + lease")]
        master -->|"synchronous writes"| locks
        locks -.->|replication| follower1
        locks -.->|replication| follower2
    end
    appA -->|"CALL dlm.acquire, dlm.release"| master
    appB -->|"CALL dlm.acquire, dlm.release"| master
    inside -->|"acquire, release"| master
```

Every lock decision runs on the elected writer: a call that lands on
a follower is not redirected, and Lock semantics states what it
answers. Followers carry the replicated copy that becomes the next
writer on a failover.

## Contents

- [Requirements](#requirements)
- [Installation](#installation)
- [Single-node cluster](#single-node-cluster)
- [Replicaset cluster](#replicaset-cluster)
- [Two ways to use it](#two-ways-to-use-it)
  - [Over IPROTO](#over-iproto)
  - [As a Lua module](#as-a-lua-module)
- [API](#api)
  - [Arguments](#arguments)
  - [Lock semantics](#lock-semantics)
  - [Access](#access)
  - [Module errors](#module-errors)
  - [Core errors](#core-errors)
  - [Metrics](#metrics)
- [Collecting expired lock rows](#collecting-expired-lock-rows)
- [Development](#development)
- [License](#license)

## Requirements

Tarantool 3.3.1 or newer (CE or EE) and `tt` 2.10 or newer.

## Installation

DLM ships as a single rock named `dlm`. It contains both the Lua
library and the Tarantool 3 application role. The rockspec of every
release stands on the static rocks server the repository publishes
through GitHub Pages; name the version you install, the server also
carries an `scm` entry and `tt rocks` prefers it over any release:

```sh
tt rocks install dlm 0.1.0 --server=https://oleg-jukovec.github.io/dlm/
```

The `--server` option adds this server to the ones `tt rocks` already
uses, it does not replace them. Building from a checkout stays the way
to install an unrevised tree:

```sh
tt rocks make
```

Enable the role in the Tarantool 3 instance config:

```yaml
roles: [roles.dlm]
```

The dlm role takes no configuration parameters: an entry for it in
`roles_cfg` may stay empty, and an entry carrying any parameter makes
the instance fail to start with an error naming the role.

Two config keys are deployment requirements rather than tuning knobs —
every example below sets them:

- `replication.failover: election` — lock writes need an elected
  read-write master owning the synchronous-transaction queue; even a
  single instance is such a master.
- `database.use_mvcc_engine: true` — lock decisions run under
  read-confirmed isolation, and only the MVCC engine draws the line
  between written and confirmed: without it a lock answer can rest on
  a write the cluster never accepts.

An `execute` grant on the two stored procedures for every CALLer is the
third requirement — see [Access](#access).

## Single-node cluster

The smallest deployment that runs DLM: a single instance with an
election. It self-elects at bootstrap and serves every lock operation;
lock state lives in its WAL and snapshot, so the locks survive
restarting the solo instance.

```yaml
credentials:
  users:
    app_user:
      password: secret
      privileges:
        - permissions: [execute]
          functions: [dlm.acquire, dlm.release]

replication:
  failover: election

database:
  use_mvcc_engine: true

groups:
  storage:
    replicasets:
      replicaset-001:
        instances:
          solo:
            roles: [roles.dlm]
            iproto:
              listen:
                - uri: '127.0.0.1:3301'
```

## Replicaset cluster

The shape DLM is meant to run in: one storage group, one replicaset,
three instances of it, the role enabled on each. The election makes one
of the three the read-write master at a time; no instance is the
designated writer, and a failover elects a new one. With three
instances the default quorums are two, so the service keeps taking
lock writes through the loss of one instance; below a majority no
instance is writable.

The `replicator` credential and its advertised peer login are what let
the replicas join the replicaset: a solo instance has no peer to join
from and needs neither.

```yaml
credentials:
  users:
    replicator:
      password: secret
      roles: [replication]
    app_user:
      password: secret
      privileges:
        - permissions: [execute]
          functions: [dlm.acquire, dlm.release]

replication:
  failover: election

database:
  use_mvcc_engine: true

groups:
  storage:
    replicasets:
      replicaset-001:
        iproto:
          advertise:
            peer:
              login: replicator
        instances:
          dlm-1:
            roles: [roles.dlm]
            iproto:
              listen:
                - uri: '127.0.0.1:3311'
          dlm-2:
            roles: [roles.dlm]
            iproto:
              listen:
                - uri: '127.0.0.1:3312'
          dlm-3:
            roles: [roles.dlm]
            iproto:
              listen:
                - uri: '127.0.0.1:3313'
```

## Two ways to use it

There is one lock state and two entry points to it. They serve the
same locks: one taken through either of them is held, refreshed and
released through the other.

1. Over IPROTO, through the stored procedures the role registers. Any
   IPROTO client uses DLM with no DLM code on its side.
2. As a Lua module, from code running inside a Tarantool 3 instance:
   `require('dlm')` returns the module, has no side effects and sets
   no global.

### Over IPROTO

The role registers exactly two stored procedures:

| Procedure     | What it does                                                                   | Arguments                                        | Result               |
| ------------- | ------------------------------------------------------------------------------ | ------------------------------------------------ | -------------------- |
| `dlm.acquire` | takes the named lock for `ttl` seconds and answers the token that now holds it | `name` string, `ttl` integer, `opts` map or nil | `{token = <string>}` |
| `dlm.release` | deletes the lock when the token matches the one that holds it                  | `name` string, `token` string or `nil` / `NULL`  | `NULL`               |

```lua
local net_box = require('net.box')

local conn = net_box.new('127.0.0.1:3301',
                         {user = 'app_user', password = 'secret'})
local taken = conn:call('dlm.acquire', {'report-builder', 60})
conn:call('dlm.release', {'report-builder', taken.token})

-- Wait up to 10 seconds for a lock somebody else may hold.
local held = conn:call('dlm.acquire',
                       {'report-builder', 60,
                        {token = 'me', timeout = 10}})
```

A CALLer needs the `execute` privilege on the two procedures, granted
by the cluster config (see Access below), and needs no privilege on
the lock space itself.

### As a Lua module

| Function                             | What it does                                                                                                          | Result                                               |
| ------------------------------------ | --------------------------------------------------------------------------------------------------------------------- | ---------------------------------------------------- |
| `dlm.acquire(name, ttl[, opts])`     | takes the named lock for `ttl` seconds, refreshes a lease the carried token holds, refuses a lock another token holds | `{token = <string>}`                                 |
| `dlm.release(name, token)`           | deletes the lock when `token` is the one holding it                                                                   | nothing                                              |
| `dlm.init()`                         | creates the lock space; the DLM role calls it, an application normally does not                                       | nothing                                              |
| `dlm.free()`                         | drops the lock space and every lease in it                                                                            | nothing                                              |
| `dlm.iterate_expired(task or space)` | hands a GC task an iterator over the expired leases, cut at the first live one; the DLM role installs it for GC tasks | iterator over the rows expired before the pass began |
| `dlm.collect_expired(space, args, tuple)` | collects one row a GC task judged collectable, deciding again in the deleting transaction; the DLM role installs it for GC tasks | nothing |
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
```

The DLM role owns the module's lifecycle: it calls `dlm.init()` on
the read-write master as its config-apply pass, and a follower defers
the job until an election promotes it. An application calls
`dlm.init()` by hand only to restore the space after a `dlm.free()`
or to use the Lua API on an instance that runs no role. `dlm.free()`
ends every lease it holds and tells no holder: lock calls answer
`DLM_NOT_INITIALIZED` until `dlm.init()` runs again.

```lua
-- The manual case: free() drops the lock space and every lease in it,
-- init() restores the lock calls.
dlm.free()
dlm.init()
```

Removing DLM from a cluster is taking the role out of every instance's
`roles:`, then `dlm.free()` plus `box.schema.func.drop('dlm.acquire')`
and `box.schema.func.drop('dlm.release')` on the read-write master.

`dlm.acquire` and `dlm.release` are the same functions the two stored
procedures run, so both entry points behave identically. Arguments
and Lock semantics below state the rules every answer follows.

## API

### Arguments

| Argument  | Type                      | Constraint                                                           |
| --------- | ------------------------- | -------------------------------------------------------------------- |
| `name`    | string                    | 1..255 bytes                                                         |
| `ttl`     | integer, seconds          | at least 1, no upper bound, never a default                          |
| `opts`    | map, `acquire` only       | only the keys `token` and `timeout` below, no positional token       |
| `token`   | string, or `nil` / `NULL` | 1..255 bytes; `acquire` takes it in `opts`, `release` may omit it    |
| `timeout` | integer, seconds          | at least 0, no upper bound; how long a conflicting `acquire` waits   |

Anything malformed — a wrong argument count, a wrong-typed `name`,
`ttl`, `opts`, or `release` token — is refused with `DLM_ILLEGAL_PARAMS`
before a lock is read or written. Over IPROTO a msgpack `NULL` is a
value, not an absence: a `NULL` in an `acquire` options position, the
options argument or any option value, is refused the same way, while
a `NULL` `release` token is well formed input that can only end in
`DLM_STALE_TOKEN` or `DLM_NOT_FOUND`. A `timeout` of `0` means one
attempt, like no `timeout` at all.

`acquire` returns `{token = <string>}` for both entry points.
`release` returns nothing over Lua and `NULL` over IPROTO; every
other outcome is an error.

### Lock semantics

```mermaid
flowchart TD
    call["acquire(name, ttl[, opts])"] --> state{"the state of the name<br/>on the writer"}
    state -- "absent, or lease expired" --> grant["granted: carried token or minted UUID,<br/>ttl counts from that moment"]
    state -- "held, opts.token is the holder" --> refresh["refreshed: same token,<br/>lease extended, at once"]
    state -- "held by another token" --> conflict{"opts.timeout?"}
    conflict -- "absent" --> inuse["DLM_IN_USE"]
    conflict -- "seconds" --> wait["repeat the decision until the name<br/>frees, the lease dies, or the<br/>patience runs out"]
    wait -- "wins" --> grant
    wait -- "patience runs out" --> inuse
```

The picture draws one acquire attempt's decision; the bullets state
the rules in full — release's refusals, what a call on a follower
answers, and what happens to a dead row among them.

- A lock is held by an exact token string: pass your own token or let
  DLM mint a UUID, and the effective token is always returned.
- Only the current token changes a lock: releasing with any other
  token — `NULL` included — reports `DLM_STALE_TOKEN`.
- Acquiring a lock with the token that already holds it extends the
  lease and returns the same token. That is how a lease is refreshed,
  and it makes a re-sent request with your own token idempotent. A
  generated token whose reply was lost cannot be retried: the lock
  stays `DLM_IN_USE` for its holder until its lease expires.
- A lock somebody else holds answers `DLM_IN_USE` at once unless the
  `acquire` carries `opts.timeout`: the server then repeats the
  acquire decision in the request's own fiber, at most once every
  0.1 s, until the holder lets go, the lease expires (the takeover
  lands exactly at expiry), or the patience runs out. The wait is
  patience, not a lease: the ttl still counts from the moment the
  wait wins. A wait that runs out reports the same `DLM_IN_USE` as an
  immediate conflict.
- A wait queues nobody and promises no fairness: every attempt races
  against everyone else, a caller that did not ask to wait can
  snatch a just-freed lock from under waiters, and a holder that
  keeps refreshing can starve them. The service keeps no wait state.
- A refresh never waits: a caller whose token already holds the lock
  is answered at once, however large its `timeout`.
- A client disconnect does not cancel the request: an abandoned
  waiter keeps trying and can still take the lock when it frees. If
  a waiting `acquire` may be retried, pass your own token: re-sending
  the same call converges on the refresh path.
- An expired lock is free to take; its row may linger until the next
  acquire replaces it.
- Lock state is written synchronously (`is_sync`), so it survives an
  RW failover. The decisions need the elected read-write master and
  the MVCC engine behind read-confirmed isolation of the deployment
  requirements above.
- Calls run where they arrive. A write on a follower fails with a core
  error; DLM neither redirects nor retries. A read on a follower answers
  from that instance's own confirmed copy, so it is as fresh as
  replication has made it: a lock the master just took may not be
  visible there yet. A waiting `acquire` on a follower polls that same
  copy: for a lock the copy shows held the wait runs to the caller's
  own deadline and reports `DLM_IN_USE`; for a lock the copy shows
  free the core's own read-only refusal comes at once. Nothing about a
  wait is routed or kept by the service.

### Access

The role owns the DLM schema: it creates the lock space and registers
the two stored procedures on the read-write instance. They replicate,
and the role's `box.status` watcher registers them on an instance that
becomes read-write without them. DLM never creates users, roles or
grants: access is declared in the cluster config, where `execute` on
the two procedures is enough.

```yaml
groups:
  dlm_group:
    credentials:
      users:
        app_user:
          password: secret
          privileges:
            - permissions: [execute]
              functions: [dlm.acquire, dlm.release]
```

The stored procedures are `setuid`, so a granted CALLer changes lock
state without any grant on the lock space.

### Module errors

Every error DLM raises carries a `type` and a `code`, and both survive
IPROTO. Both halves are DLM's own and they stay put: the `type` is the
kind's name under the `DLM_` prefix, and the `code` is `0x444C4D` —
`DLM` in ASCII — plus the kind's position, so a number read from a log
line, a metric label or a connector names its owner and lies outside the
range the core's error registry has reached. Classify by `type`. From
Lua, read the halves rather than restating them:
`require('dlm.errors')` exposes each kind as a table carrying its
`type` and `code`, and `errors.is(err, kind)` matches the whole pair.

| `type`                | `code`  | Raised when                                                |
| --------------------- | ------- | ---------------------------------------------------------- |
| `DLM_ILLEGAL_PARAMS`  | 4475982 | an argument breaks the constraints above                   |
| `DLM_IN_USE`          | 4475983 | the lock is held by another token, at once or after a wait |
| `DLM_NOT_FOUND`       | 4475984 | release of an absent or already expired lock               |
| `DLM_STALE_TOKEN`     | 4475985 | the token is not the one that holds the lock               |
| `DLM_NOT_INITIALIZED` | 4475986 | the lock space is missing                                  |
| `DLM_READ_ONLY`       | 4475987 | `dlm.init()` or `dlm.free()` on a follower                 |

### Core errors

Whatever the core itself decides — a missing grant, a write on a
follower, a synchronous-transaction failure — reaches the caller as the
core's own error, under the core's `type` and `code`: a CALL without the
`execute` grant arrives as `AccessDeniedError`/42 and a write on a
follower as `ClientError`/7. DLM never rewrites one, and none of the six
kinds above classifies it.

### Metrics

DLM accounts what the lock service does into the Tarantool
[`metrics`](https://github.com/tarantool/metrics) module's registry: it
registers six collectors there, and the module's own plugins export
them beside Tarantool's stats — exposition is the module's job, and
DLM ships no exporter and no metrics API of its own.

| Metric | Kind | What it counts | Supported since Tarantool |
| ------ | ---- | -------------- | ------------------------- |
| `dlm_locks_stored` | gauge | rows `dlm_locks` holds on this instance, expired rows still stored included, read when the metric is collected | 3.3.1 |
| `dlm_locks_granted_total` | counter | locks `dlm.acquire` took over an absent or expired row | 3.3.1 |
| `dlm_locks_refreshed_total` | counter | leases `dlm.acquire` extended with the token already holding them | 3.3.1 |
| `dlm_locks_released_total` | counter | live rows `dlm.release` deleted | 3.3.1 |
| `dlm_locks_expired_total` | counter | expired rows `dlm.iterate_expired` handed to the GC task | 3.3.1 |
| `dlm_errors_total` | counter | errors DLM raised, labeled by `type` with the `DLM_*` kinds of the table above | 3.6.1 |

The five unlabeled entries need only the metrics module Tarantool
bundles, so they are live at DLM's 3.3.1 floor; without the module
DLM runs unchanged and publishes no dlm metrics, and DLM never
installs the module and adds no dependency for it. `dlm_errors_total`
needs collector labels, which Tarantool has bundled since 3.6.1: the
labeled counter is live from 3.6.1, and a newer module rock enables
it on older releases; an instance whose module cannot declare labels
publishes the other five metrics and accounts no errors.
`metrics.clear()` drops the dlm entries until the next lock
operation or config pass registers them again.

Every series is per instance, never a cluster total: a counter bumps
on the instance that ran the operation and restarts after a restart
or an RW failover, so read it as a rate. DLM publishes no wait or
queue statistics, no per-lock-name labels and no latency histograms:
v0.1 keeps no wait state and Tarantool's own request statistics
cover latency.

## Collecting expired lock rows

DLM never removes an expired lock row itself: pruning the lock space
is the operator's choice. The config below pairs `roles.dlm` with the
expirationd role in a three-instance replicaset and declares one
garbage collection task over `dlm_locks`; the pairing needs
`expirationd >= 1.7.0` installed. The task decides from
`expires_at` through expirationd's built-in lifetime strategy and
names the two hooks the DLM role installs in every instance of the
group: `dlm.iterate_expired`, a cutter that cuts each pass at the
first lease that was still alive when the pass began, so a pass costs
the dead rows and not the whole space, and `dlm.collect_expired`, a
collector that deletes a row only if a fresh read inside the deleting
transaction still finds it expired. A hand-over the collector cannot
read — no lock name in the row it is given — is refused with
`DLM_ILLEGAL_PARAMS`.

```yaml
credentials:
  users:
    replicator:
      password: secret
      roles: [replication]
    app_user:
      password: secret
      privileges:
        - permissions: [execute]
          functions: [dlm.acquire, dlm.release]

replication:
  failover: election

database:
  use_mvcc_engine: true

roles: [roles.dlm, roles.expirationd]

roles_cfg:
  roles.expirationd:
    collect_expired_locks:
      space: dlm_locks
      options:
        args:
          time_create_field: expires_at
          lifetime_in_seconds: 0
        iterate_with: dlm.iterate_expired
        process_expired_tuple: dlm.collect_expired
        full_scan_delay: 1

groups:
  storage:
    replicasets:
      replicaset-001:
        iproto:
          advertise:
            peer:
              login: replicator
        instances:
          dlm-gc-1:
            iproto:
              listen:
                - uri: '127.0.0.1:3321'
          dlm-gc-2:
            iproto:
              listen:
                - uri: '127.0.0.1:3322'
          dlm-gc-3:
            iproto:
              listen:
                - uri: '127.0.0.1:3323'
```

- The task is declared without `is_master_only`, so it starts on
  every instance and expirationd runs it only on a writable one:
  the elected read-write master is the only collector, and a master
  promoted by an election collects again with no config reload. The
  followers see the deletions through replication. Deletes are
  synchronous like every write to `dlm_locks`: with no quorum the
  delete fails, expirationd reports the task issue and retries, and
  lock answers are unaffected either way.
- `expires_at` and `acquired_at` are seconds since the Epoch. The
  group's instances must run synchronized clocks — DLM neither
  detects a clock step nor compensates for one: a step moves every
  lease verdict by its size, backward extending held leases and
  lengthening waits in flight, forward shortening them, and a step
  larger than a lease making a held lock expired and collectable.
- A task whose hooks can yield between reading a row and deciding
  its fate — a custom `is_expired` among them — names
  `dlm.collect_expired` as its `process_expired_tuple` and leaves
  `atomic_iteration` unset. A verdict carried over a yield is stale
  by the time it runs: a holder may have refreshed the lease inside
  the window. The collector takes that verdict again from a fresh
  read inside the very transaction that deletes, so a concurrently
  refreshed lease always survives the window, and the conflict a
  racing write would raise is contained inside the collect rather
  than reaching the task: expirationd's worker fiber survives every
  pass, and a spared row is simply decided again by the next one.
  (`atomic_iteration` also keeps the lease — MVCC aborts the
  conflicting batch — but every aborted batch costs the worker fiber
  and expirationd restarts the task; the collector pays nothing.)

## Development

Build, test and contribution instructions live in CONTRIBUTING.md, the
release history in CHANGELOG.md.

## License

BEER-WARE, see LICENSE.
