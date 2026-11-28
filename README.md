# DLM - Distributed Lock Manager for Tarantool 3

DLM provides cluster-wide exclusive locks for Tarantool 3
applications: any instance of a cluster locks a named resource against
every other instance, and the lock state lives in the cluster itself,
so no external coordination service is required.

## Requirements

Tarantool 3.3.1 or newer (CE or EE) and `tt`.

## Installation

DLM ships as a single rock named `dlm`. It contains both the Lua
library and the Tarantool 3 application role. The rock is not
published to a rocks repository yet, so build it from a checkout:

```sh
tt rocks make
```

Enable the role in the Tarantool 3 instance config:

```yaml
roles: [roles.dlm]
```

## Single-node cluster

The smallest deployment that runs DLM is a single instance with an
election: it self-elects at bootstrap, owns the
synchronous-transaction queue and serves every lock operation. Lock
state lives in that instance's WAL and snapshot, so the locks survive
restarting the solo instance. The example enables the MVCC engine,
which the lock decisions read through, and grants a CALLer EXECUTE on
the two stored procedures.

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
of the three the read-write master at a time; the lock table replicates
to all three, so any instance answers lock reads and one answers lock
writes. No instance is the designated writer: which one takes the
writes is the election's choice at bootstrap and again after a
failover. The `replicator` credential and its advertised peer login are
what let the replicas join the replicaset: a solo instance has no peer
to join from and needs neither. With three instances the default
quorums are two, so the service elects a new read-write master and
keeps taking lock writes through the loss of one instance; below a
majority no instance is writable.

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

| Procedure     | Arguments                                                      | Result               |
| ------------- | -------------------------------------------------------------- | -------------------- |
| `dlm.acquire` | `name` string, `ttl` integer, `opts` map or none               | `{token = <string>}` |
| `dlm.release` | `name` string, `token` string or `nil` / `NULL`                | `NULL`               |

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

| Function                             | Result                          |
| ------------------------------------ | ------------------------------- |
| `dlm.acquire(name, ttl[, opts])`     | `{token = <string>}`            |
| `dlm.release(name, token)`           | nothing                         |
| `dlm.init()`                         | nothing                         |
| `dlm.free()`                         | nothing                         |
| `dlm._VERSION`                       | module version, a semver string |

```lua
local dlm = require('dlm')

local token = dlm.acquire('report-builder', 60).token
dlm.release('report-builder', token)

-- Wait up to 10 seconds, then give up: IN_USE.
local held = dlm.acquire('report-builder', 60,
                         {token = 'me', timeout = 10}).token
```

`dlm.acquire` and `dlm.release` are the same functions the two stored
procedures run, so both entry points behave identically.

`dlm.init()` and `dlm.free()` have no stored procedures behind them:
they create and drop the lock space, and an application normally
never calls them because the role does. `dlm.free()` leaves the two
procedures registered and callable: they answer `NOT_INITIALIZED`
until the next `dlm.init()`.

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
`ttl`, `opts`, or `release` token — is refused with `ILLEGAL_PARAMS`
before a lock is read or written. Over IPROTO a msgpack `NULL` is a
value, not an absence: a `NULL` in an `acquire` options position, the
options argument or any option value, is refused the same way, while
a `NULL` `release` token is well formed input that can only end in
`STALE_TOKEN` or `NOT_FOUND`. A `timeout` of `0` means one attempt,
like no `timeout` at all.

`acquire` returns `{token = <string>}` for both entry points.
`release` returns nothing over Lua and `NULL` over IPROTO; every
other outcome is an error.

### Lock semantics

- A lock is held by an exact token string: pass your own token or let
  DLM mint a UUID, and the effective token is always returned.
- Only the current token changes a lock: releasing with any other
  token — `NULL` included — reports `STALE_TOKEN`.
- Acquiring a lock with the token that already holds it extends the
  lease and returns the same token. That is how a lease is refreshed,
  and it makes a re-sent request with your own token idempotent. A
  generated token whose reply was lost cannot be retried: the lock
  stays `IN_USE` for its holder until its lease expires.
- A lock somebody else holds answers `IN_USE` at once unless the
  `acquire` carries `opts.timeout`: the server then repeats the
  acquire decision in the request's own fiber, at most once every
  0.1 s, until the holder lets go, the lease expires (the takeover
  lands exactly at expiry), or the patience runs out. The wait is
  patience, not a lease: the ttl still counts from the moment the
  wait wins. A wait that runs out reports the same `IN_USE` as an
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
  RW failover. The service needs an elected read-write master owning
  the synchronous-transaction queue; with `replication.failover:
  election` even a single instance is such a master. Its decisions run
  under read-confirmed isolation, so the lock service relies on the
  MVCC engine, which both examples enable.
- Calls run where they arrive. A write on a follower fails with a core
  error; DLM neither redirects nor retries. A read on a follower answers
  from that instance's own confirmed copy, so it is as fresh as
  replication has made it: a lock the master just took may not be
  visible there yet. A waiting `acquire` on a follower polls that same
  copy: for a lock the copy shows held the wait runs to the caller's
  own deadline and reports `IN_USE`; for a lock the copy shows free the
  read-only core error comes at once. Nothing about a wait is routed or
  kept by the service.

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
IPROTO. Classify by `type`. The codes are DLM's own tags rather than
core error numbers; `ILLEGAL_PARAMS` is the one number taken from the
core namespace under that name.

| `type`            | `code` | Raised when                                                |
| ----------------- | ------ | ---------------------------------------------------------- |
| `ILLEGAL_PARAMS`  | 1      | an argument breaks the constraints above                   |
| `IN_USE`          | 2      | the lock is held by another token, at once or after a wait |
| `NOT_FOUND`       | 3      | release of an absent or already expired lock               |
| `STALE_TOKEN`     | 4      | the token is not the one that holds the lock               |
| `NOT_INITIALIZED` | 5      | the lock space is missing                                  |
| `READ_ONLY`       | 6      | `dlm.init()` or `dlm.free()` on a follower                 |

### Core errors

Whatever the core itself decides - a missing grant, a write on a
follower, a synchronous-transaction failure - reaches the caller as a
core error, with the core's own `type` and `code`.

## Development

Build, test and contribution instructions live in CONTRIBUTING.md.

## License

BEER-WARE, see LICENSE.
