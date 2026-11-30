--- The dlm role: the owner of the wire surface. It creates the lock
--- space and registers the two stored procedures, and it does both
--- only on the RW instance of the storage group. Grants are not the
--- role's business: the cluster config declares them (the execute
--- grant on the two stored functions under
--- credentials.users.<name>.privileges), and the config applier
--- re-issues them whenever it runs after the surface exists. The one
--- global name a garbage collection task resolves is the role's as
--- well, and unlike the two procedures apply() installs it and dlm's
--- metrics catalog on every instance of the group, a read-only one
--- included.
local log = require('log')

local core = require('dlm.core')
local metrics = require('dlm.metrics')

local role = {}

-- The two stored function names. The bodies call into dlm.core, so
-- the in-process surface and the stored procedures behind the two
-- wire names cannot drift apart.
local FUNCTIONS = {
    {name = 'dlm.acquire',
     body = 'function(...) return require("dlm.core").acquire(...) end'},
    {name = 'dlm.release',
     body = 'function(...) return require("dlm.core").release(...) end'},
}

-- install_gc_hook installs the one global key an expirationd task
-- resolves: expirationd looks a hook name up in the process globals,
-- and a stored procedure cannot serve an iterator-shaped hook, since
-- the worker takes the CALL's msgpack answer where it wants the
-- iterator. The key carries the entry's own dotted name and stays
-- flat, because a global `dlm` table would put in the instance a
-- namespace the library surface refuses. apply() calls it before its
-- read-only check: a follower runs task passes too.
function role.install_gc_hook()
    _G['dlm.iterate_expired'] = core.iterate_expired
end

-- The history the watcher needs. The core gives on_event no per
-- instance state to keep this in, so it lives in module locals:
--   last_ro    -- read-only state reported by the previous box.status
--                delivery, nil until the first delivery arrives.
--   registered -- a registration pass has completed in this process.
--   deferred   -- this process still owes a registration: apply()
--                found the instance read-only, or its own pass failed,
--                and the job is left to the next read-write status.
local last_ro
local registered
local deferred

-- role.validate accepts the roles_cfg entry the core hands it only if
-- it carries no parameter: nil or an empty table, anything else raises
-- the fixed message below.
function role.validate(config)
    -- The core delivers an empty table for an entry that declares no
    -- parameters, so nil alone is not the accepted value.
    if config ~= nil and (type(config) ~= 'table' or next(config) ~= nil) then
        -- Level 0: the applier embeds the message verbatim, and level 1
        -- would put this file's position in the operator's line.
        error('roles.dlm: no configuration parameters are defined, ' ..
              'remove the roles_cfg entry', 0)
    end
    log.info('dlm role validated')
end

-- `if_not_exists` makes creation idempotent: a second pass leaves an
-- existing function row, and the execute grants it carries, untouched.
-- setuid lets a CALLer without space rights change lock state through
-- the function. The space and the function rows replicate.
local function register()
    core.init()
    for _, fn in ipairs(FUNCTIONS) do
        box.schema.func.create(fn.name, {
            if_not_exists = true,
            language = 'lua',
            setuid = true,
            body = fn.body,
        })
    end
end

-- try_register runs one registration pass and reports whether it
-- stuck. A registration must never escape as an error: apply() aborts
-- startup when it raises, and the watcher runs in a core fiber, so the
-- failure is logged here instead.
local function try_register()
    local ok, err = pcall(register)
    if not ok then
        log.error('dlm role registration failed: %s', tostring(err))
        return false
    end
    log.info('dlm role applied on the RW instance')
    return true
end

-- surface_present is whether the wire surface exists: the two stored
-- functions, however they got there -- registered here or replicated
-- from the master. The lock space is deliberately not part of the
-- check: free() drops it and leaves the functions callable, which is
-- a state the service documents rather than repairs.
local function surface_present()
    for _, fn in ipairs(FUNCTIONS) do
        if box.func[fn.name] == nil then
            return false
        end
    end
    return true
end

-- watcher_rule answers one question about a box.status delivery: must
-- it run a registration pass? It reads only the watcher history, so no
-- box state is involved. It sits on the role table rather than as a
-- local so that the unit suite can drive it; the core never calls it.
--
-- The history, not just the current status, is what makes the answer
-- correct. The core delivers the current status to a role watcher
-- shortly after apply(), so a rule that looked only at the current
-- status would run a second registration pass at every boot and
-- re-create whatever was dropped in between. So:
--
--   * a read-only delivery never registers anything;
--   * a read-write delivery registers when apply() deferred the job to
--     the first read-write status, or when the instance has come back
--     read-write after a read-only delivery;
--   * any other read-write delivery does nothing, so a hole punched in
--     the surface while the instance stays read-write stays open.
function role.watcher_rule(history, is_ro)
    if is_ro ~= false then
        return false
    end
    if history.registered then
        return history.last_ro == true
    end
    return history.deferred
end

-- role.apply installs the GC hook name and the metrics catalog on every
-- instance, then registers on an instance that is already RW. A config
-- pass that runs while the instance is still a follower writes nothing
-- into a follower's local schema; it defers to the watcher instead. A
-- pass that fails is deferred the same way, so the job waits for a
-- read-write delivery rather than for a retry nobody asked for.
function role.apply(_)
    role.install_gc_hook()
    metrics.register()
    if box.info.ro then
        deferred = true
        log.info('dlm: schema and functions come by replication, or ' ..
                 'from on_event once this instance turns RW')
        return
    end
    registered = try_register()
    deferred = not registered
end

-- role.on_event is the deferred path and the failover path: it follows
-- the instance's read-only state and registers when the instance
-- enters read-write and the surface is not there.
--
-- The instance has to confirm what the delivery says: during shutdown
-- the core also broadcasts a status, and a dying master that registers
-- then races the promoted one for the schema rows, so only a fully
-- running, non-read-only instance may write.
function role.on_event(_, key, value)
    if key ~= 'box.status' or value == nil then
        return
    end
    local is_ro = value.is_ro
    local history = {last_ro = last_ro, registered = registered,
                     deferred = deferred}
    last_ro = is_ro
    if not role.watcher_rule(history, is_ro) then
        return
    end
    if box.info.ro or box.info.status ~= 'running' then
        return
    end
    -- The surface is already there, replicated or registered by an
    -- earlier pass: the deferral is satisfied without touching the
    -- schema, and nothing is recreated over replicated rows.
    if surface_present() then
        deferred = false
        return
    end
    -- A failed pass keeps the job pending: the next read-write
    -- delivery runs it, and no delivery that is not a change does.
    registered = try_register() or registered
    deferred = not registered
end

-- role.stop only logs: there are no fibers to cancel, and taking the
-- role out of the config deliberately leaves the space, the stored
-- functions and the hook name alone -- dropping them is an explicit
-- act.
function role.stop()
    log.info('dlm role stopped')
end

return role
