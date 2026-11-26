--- Unit tests for the dlm module surface: what require('dlm') exposes,
--- what it must not expose, and that requiring it touches nothing.
---
--- Pure Lua: no box.cfg; table inspection only.
local t = require('luatest')

local g = t.group('dlm_module')

-- test_no_global_before_require checks the clean starting point.
function g.test_no_global_before_require()
    t.assert(rawget(_G, 'dlm') == nil, 'no global dlm may exist before requiring')
end

-- test_require_creates_no_global checks that requiring the module
-- never installs a global: a global `dlm` table would expose a
-- CALL-able name once the stored procedures are gone.
function g.test_require_creates_no_global()
    local dlm = require('dlm')
    t.assert_type(dlm, 'table')
    t.assert(rawget(_G, 'dlm') == nil, 'requiring dlm must not create a global')
end

-- test_surface_is_exactly_the_documented_fields checks that the table
-- holds init, acquire, release, free and _VERSION and nothing else.
function g.test_surface_is_exactly_the_documented_fields()
    local dlm = require('dlm')
    local surface = {
        init = 'function',
        acquire = 'function',
        release = 'function',
        free = 'function',
        _VERSION = 'string',
    }
    for name, want_type in pairs(surface) do
        t.assert_type(dlm[name], want_type,
                      ('dlm.%s must be a %s'):format(name, want_type))
    end
    for name in pairs(dlm) do
        t.assert(surface[name] ~= nil,
                 ('dlm.%s is not part of the public surface'):format(name))
    end
end

-- test_surface_functions_are_the_core_functions checks that the Lua
-- surface neither wraps nor forks the core: the stored procedures and
-- the module call the same code, so local and wire behavior cannot
-- drift apart.
function g.test_surface_functions_are_the_core_functions()
    local dlm = require('dlm')
    local core = require('dlm.core')
    t.assert_equals(dlm.init, core.init)
    t.assert_equals(dlm.acquire, core.acquire)
    t.assert_equals(dlm.release, core.release)
    t.assert_equals(dlm.free, core.free)
end

-- test_version_single_source checks that _VERSION mirrors
-- dlm/version.lua, the one place the version string lives.
function g.test_version_single_source()
    t.assert_equals(require('dlm')._VERSION, require('dlm.version'))
end
