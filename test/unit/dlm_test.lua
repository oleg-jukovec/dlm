--- The published surface of `require('dlm')`: the exports it carries,
--- the version it reports, and that requiring it installs no name and
--- registers no collector.
---
--- Pure Lua: no box.cfg, table inspection only.
local t = require('luatest')

local g = t.group('dlm_module')

-- The published export set, one entry per name, with the kind of value
-- a caller may rely on.
local SURFACE = {
    _VERSION = 'string',
    init = 'function',
    free = 'function',
    acquire = 'function',
    release = 'function',
    iterate_expired = 'function',
    collect_expired = 'function',
}

-- global_names snapshots the process globals under a name.
local function global_names()
    local names = {}
    for name in pairs(_G) do
        names[name] = true
    end
    return names
end

-- registered_dlm_series lists the collectors the metrics module of this
-- process holds that carry dlm's own names.
local function registered_dlm_series()
    local found = {}
    for _, collector in pairs(require('metrics').collectors()) do
        if collector.name:match('^dlm_') then
            found[#found + 1] = collector.name
        end
    end
    return found
end

-- test_no_global_dlm_before_require checks that the suite process holds
-- no global dlm name before the module is required.
function g.test_no_global_dlm_before_require()
    t.assert(rawget(_G, 'dlm') == nil, 'no global dlm name may exist here')
end

-- test_require_installs_no_global_name checks that requiring the module
-- leaves the process globals as it found them: a global dlm table would
-- expose a CALL-able name that bypasses the stored procedures.
function g.test_require_installs_no_global_name()
    local before = global_names()
    require('dlm')
    local installed = {}
    for name in pairs(global_names()) do
        if before[name] == nil then
            installed[#installed + 1] = name
        end
    end
    t.assert_equals(installed, {}, 'requiring dlm installs no global name')
end

-- test_exports_are_exactly_the_published_set checks that the module
-- carries the seven published exports, each with its kind of value, and
-- nothing else.
function g.test_exports_are_exactly_the_published_set()
    local dlm = require('dlm')
    local missing, extra = {}, {}
    for name, want_type in pairs(SURFACE) do
        if type(dlm[name]) ~= want_type then
            missing[#missing + 1] = ('%s is not a %s'):format(name, want_type)
        end
    end
    for name in pairs(dlm) do
        if SURFACE[name] == nil then
            extra[#extra + 1] = name
        end
    end
    t.assert_equals(missing, {}, 'every published export is present')
    t.assert_equals(extra, {}, 'the module exports nothing beyond the published set')
end

-- test_version_is_a_semver_string checks that _VERSION is the semver
-- string README documents, in the one place the module publishes it.
function g.test_version_is_a_semver_string()
    local reported = require('dlm')._VERSION
    t.assert_type(reported, 'string', 'the version is a string')
    t.assert(reported:match('^%d+%.%d+%.%d+$') ~= nil,
             ('the version is a semver string, got %s'):format(tostring(reported)))
end

-- test_requiring_the_module_registers_no_collector checks that loading
-- the surface leaves the metrics registry as it found it: the catalog
-- comes from a config pass, never from a require.
function g.test_requiring_the_module_registers_no_collector()
    local before = #registered_dlm_series()
    require('dlm')
    t.assert_equals(#registered_dlm_series(), before,
                    'requiring dlm registers no collector')
end
