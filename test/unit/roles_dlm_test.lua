--- Unit tests for the `roles.dlm` stub contract.
--
-- Pure Lua: the stub must not need box, so its three core-mandated
-- fields must work when the module is simply required. Booting a real
-- instance with `roles: [roles.dlm]` is covered by
-- test/integration/role_boot_test.lua.
local t = require('luatest')

local g = t.group('dlm_role_stub')

-- test_role_defines_the_core_mandated_fields checks that the role table
-- has validate/apply/stop: Tarantool 3 aborts the startup of an instance
-- whose role misses any of them.
function g.test_role_defines_the_core_mandated_fields()
    local role = require('roles.dlm')
    t.assert_type(role, 'table')
    for _, name in ipairs({'validate', 'apply', 'stop'}) do
        t.assert_type(role[name], 'function',
                      ('role must define %s()'):format(name))
    end
end

-- test_stub_accepts_any_role_config checks that the stub accepts and
-- ignores whatever the core passes as `roles_cfg.dlm`: nil when the
-- instance configures no `roles_cfg` at all, or any other value.
function g.test_stub_accepts_any_role_config()
    local role = require('roles.dlm')
    role.validate(nil)
    role.apply(nil)
    role.validate('anything')
    role.apply('anything')
end

-- test_stop_is_idempotent checks that stop() survives repeated calls:
-- the core may call it more than once over the lifetime of an instance.
function g.test_stop_is_idempotent()
    local role = require('roles.dlm')
    role.stop()
    role.stop()
end
