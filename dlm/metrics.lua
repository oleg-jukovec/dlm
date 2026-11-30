--- The dlm catalog in the Tarantool metrics module's registry: the
--- accounting hooks the service calls, and the sample behind the one
--- gauge.
---
--- The metrics module is an optional integration: a failed lookup is
--- remembered for the process, costs one log line, and leaves every
--- hook a no-op. The lookup, the version read, the registration and
--- every collector mutation run protected, so nothing here can change
--- a lock answer.

local log = require('log')

local metrics = {}

local SPACE_NAME = 'dlm_locks'

local STORED = 'dlm_locks_stored'
local GRANTED = 'dlm_locks_granted_total'
local REFRESHED = 'dlm_locks_refreshed_total'
local RELEASED = 'dlm_locks_released_total'
local EXPIRED = 'dlm_locks_expired_total'
local ERRORS = 'dlm_errors_total'

-- The published catalog: these exact names, kinds, help strings and
-- labels, exported by whatever metrics exporter the operator wires up.
-- The labeled entry registers only where the loaded module can declare
-- labels (supports_labels).
local CATALOG = {
    {name = STORED, kind = 'gauge',
     help = 'Lock rows currently stored in dlm_locks on this instance'},
    {name = GRANTED, kind = 'counter',
     help = 'Locks taken by dlm.acquire on this instance'},
    {name = REFRESHED, kind = 'counter',
     help = 'Leases refreshed by dlm.acquire on this instance'},
    {name = RELEASED, kind = 'counter',
     help = 'Locks released by dlm.release on this instance'},
    {name = EXPIRED, kind = 'counter',
     help = 'Expired lock rows handed to a consumer by dlm.iterate_expired '
            .. 'on this instance'},
    {name = ERRORS, kind = 'counter', labels = {'type'},
     help = 'Errors raised by dlm on this instance, by kind'},
}

-- The metrics module as this process sees it: nil until the first
-- registration looks it up, false once that lookup has failed.
local installed
-- Whether the loaded module can carry the catalog's labeled entry:
-- nil until read, then fixed for the life of the process.
local labels_supported

-- supports_labels answers whether the loaded module declares a
-- collector's label set: the module gained declared labels in 1.4.0,
-- and a build carries whatever release it bundled, so the check reads
-- the loaded module's own reported version against that floor. A
-- module that reports no parsable version, or refuses the read, is
-- treated as predating labels: the read is the one step on this path
-- a loaded module can answer with an error, and a refusal may not
-- reach a caller as a changed verdict.
local function supports_labels()
    if labels_supported == nil then
        local readable, reported = pcall(function()
            return tostring(installed._VERSION or '')
        end)
        local major, minor
        if readable then
            major, minor = reported:match('^(%d+)%.(%d+)')
            major, minor = tonumber(major), tonumber(minor)
        end
        labels_supported = major ~= nil and minor ~= nil and
                           (major > 1 or (major == 1 and minor >= 4))
    end
    return labels_supported
end

-- Catalog name -> the collector dlm registered, empty while the
-- catalog is not live.
local collectors = {}
-- A registry that raises is reported once, not on every operation.
local broken_reported

-- sample_stored feeds the gauge at every collection. It samples this
-- instance's own copy of the lock space, so a follower exports the
-- row count replication has given it and the reading includes the
-- inert rows dlm keeps until they are re-taken or collected. It never
-- raises: an unconfigured box, a dropped space or a collector the
-- operator removed leaves the gauge unsampled instead of breaking the
-- whole collection.
local function sample_stored()
    pcall(function()
        local space = rawget(box, 'space')
        local stored = collectors[STORED]
        if space == nil or stored == nil then
            return
        end
        local rows = space[SPACE_NAME]
        stored:set(rows ~= nil and rows:count() or 0)
    end)
end

-- metrics.register re-asserts the catalog in the registry and reports
-- whether the catalog is live. It is idempotent, and it is the
-- self-healing path: a registry the operator cleared with
-- metrics.clear() is refilled by the next lock operation or config
-- pass, with counters starting over from zero. apply() calls it on
-- every instance of the group, a follower included, so the gauge
-- exports from boot.
function metrics.register()
    if installed == false then
        return false
    end
    if installed == nil then
        local ok, loaded = pcall(require, 'metrics')
        if not ok then
            log.info('dlm: the metrics module is not installed, no dlm '
                     .. 'metrics are published')
            installed = false
            return false
        end
        installed = loaded
    end

    local labeled = supports_labels()
    local registered = {}
    local ok, err = pcall(function()
        for _, entry in ipairs(CATALOG) do
            if entry.labels == nil or labeled then
                registered[entry.name] = installed[entry.kind](entry.name, entry.help,
                                                               nil, entry.labels)
            end
        end
        installed.register_callback(sample_stored)
    end)
    if not ok then
        if not broken_reported then
            broken_reported = true
            log.error('dlm: the metrics catalog could not be registered: %s',
                      tostring(err))
        end
        return false
    end
    collectors = registered
    return true
end

-- bump accounts one outcome of the named counter. It re-asserts the
-- registration first, so a cleared registry is refilled before the
-- outcome lands, and a collector mutation stays protected because the
-- registry is operator state that is mutable at runtime.
local function bump(name, delta, label_pairs)
    if delta == nil or delta <= 0 or not metrics.register() then
        return
    end
    local collector = collectors[name]
    if collector == nil then
        return
    end
    pcall(collector.inc, collector, delta, label_pairs)
end

-- metrics.granted accounts one lock taken on this instance over an
-- absent or inert row.
function metrics.granted()
    bump(GRANTED, 1)
end

-- metrics.refreshed accounts one lease extended by the token that
-- already held it.
function metrics.refreshed()
    bump(REFRESHED, 1)
end

-- metrics.released accounts one live row dlm.release deleted here.
function metrics.released()
    bump(RELEASED, 1)
end

-- metrics.expired accounts the expired rows one collection pass handed
-- to its consumer here. A hand-over is the only point inside dlm that
-- knows a pass declared a row dead, so a row counts exactly once per
-- hand-over.
function metrics.expired(rows)
    bump(EXPIRED, rows)
end

-- metrics.error accounts one raise of a dlm error kind, labeled by
-- that kind's `type`. dlm/errors.lua funnels every kind, so this is
-- one bump per raised error, at its raise site. The bump lands
-- nowhere exactly when the catalog has no labeled entry, that is on a
-- module that cannot declare collector labels.
function metrics.error(kind)
    bump(ERRORS, 1, {type = kind.type})
end

return metrics
