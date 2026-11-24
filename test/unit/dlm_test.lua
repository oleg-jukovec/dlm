--- Unit tests for the `dlm` library module.
--
-- Pure Lua: no box, the modules are resolved from the source tree, so
-- `make test` runs with the repository root as the working directory.
local t = require('luatest')

local g = t.group('dlm_package')

-- test_module_is_a_table checks that the module is a plain table: later
-- APIs are added to it as fields.
function g.test_module_is_a_table()
    t.assert_type(require('dlm'), 'table')
end

-- test_version_is_a_semver_string checks that `_VERSION` exists and is
-- a bare X.Y.Z string.
function g.test_version_is_a_semver_string()
    local dlm = require('dlm')
    t.assert_type(dlm._VERSION, 'string')
    t.assert(dlm._VERSION:match('^%d+%.%d+%.%d+$') ~= nil,
             ('dlm._VERSION must be X.Y.Z, got %s'):format(dlm._VERSION))
end

-- test_version_has_a_single_source_of_truth checks that `dlm._VERSION`
-- is exactly what `dlm/version.lua` returns, so the two can never drift
-- apart.
function g.test_version_has_a_single_source_of_truth()
    t.assert_equals(require('dlm')._VERSION, require('dlm.version'))
end
