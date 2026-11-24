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

## API

| API            | Description                       |
| -------------- | --------------------------------- |
| `dlm._VERSION` | Module version, a semver string.  |

This is the whole public Lua API of the current release. The role
module loads, logs its lifecycle and does nothing else; lock
operations are not available yet.

## Development

Build, test and contribution instructions live in CONTRIBUTING.md.

## License

BEER-WARE, see LICENSE.
