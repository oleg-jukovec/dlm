--- The dlm application role: the module that is loaded when the
-- instance config lists `roles.dlm` in `roles:`.
--
-- The role is a no-op stub: `roles_cfg.dlm` is reserved but not
-- specified yet. Tarantool 3 aborts the instance startup when a role
-- table misses any of `validate`, `apply`, `stop`, so all three are
-- defined here from the start.

local log = require('log')

local role = {}

-- validate accepts any value of `roles_cfg.dlm` and never fails; the
-- core passes nil when the instance config has no `roles_cfg.dlm`.
-- The core calls validate() before every apply() pass, so the line
-- reappears on config reloads: that is the expected behaviour.
function role.validate(_)
    log.info('dlm role stub validated (no lock semantics yet)')
end

-- apply logs the applied role and does nothing else: the stub creates
-- no fibers, no spaces and touches no box state.
function role.apply(_)
    log.info('dlm role stub applied (no lock semantics yet)')
end

-- stop logs the stopped role; the line is the only trace by which the
-- core calling stop() can be observed. There is nothing to tear down,
-- so repeated calls are safe.
function role.stop()
    log.info('dlm role stub stopped (no lock semantics yet)')
end

return role
