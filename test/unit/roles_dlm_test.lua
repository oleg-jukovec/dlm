--- The published entry set of the role and the config verdict
--- `validate` makes: an entry that declares no parameters is accepted,
--- any entry carrying one is refused with the fixed message.
---
--- Pure Lua: no box.cfg, no boot. What a booted instance does with the
--- role is pinned in the role-boot and wire suites.
local t = require('luatest')

local role = require('roles.dlm')

local g = t.group('dlm_role')

-- The message the role raises for a rejected entry, verbatim: the
-- applier embeds it into the operator's line.
local REJECT_MSG = 'roles.dlm: no configuration parameters are defined, ' ..
    'remove the roles_cfg entry'

-- ENTRIES are the shapes the core can hand validate for a roles_cfg
-- entry that carries something.
local ENTRIES = {
    {name = 'a_table_entry', entry = {foo = 'bar'}},
    {name = 'a_nested_entry', entry = {foo = {bar = 1}}},
    {name = 'an_array_entry', entry = {[1] = 2}},
    {name = 'an_array_string_entry', entry = {'a'}},
    {name = 'an_array_table_entry', entry = {[1] = {}}},
    {name = 'a_number_entry', entry = 1},
    {name = 'a_zero_entry', entry = 0},
    {name = 'an_empty_string_entry', entry = ''},
    {name = 'a_string_entry', entry = 'dlm'},
    {name = 'a_true_entry', entry = true},
    {name = 'a_false_entry', entry = false},
}

-- test_exports_are_exactly_the_role_entries checks that the role
-- exposes the four entries the config applier calls, and keeps no
-- entry for a test to reach.
function g.test_exports_are_exactly_the_role_entries()
    local published = {validate = 'function', apply = 'function',
                       on_event = 'function', stop = 'function'}
    local missing, extra = {}, {}
    for name, want_type in pairs(published) do
        if type(role[name]) ~= want_type then
            missing[#missing + 1] = ('role.%s is not a %s'):format(name, want_type)
        end
    end
    for name in pairs(role) do
        if published[name] == nil then
            extra[#extra + 1] = name
        end
    end
    t.assert_equals(missing, {}, 'every role entry the core calls is present')
    t.assert_equals(extra, {}, 'the role exports nothing beyond those four')
end

-- test_validate_accepts_no_entry checks that an instance that names the
-- role without a roles_cfg entry is accepted.
function g.test_validate_accepts_no_entry()
    local ok, err = pcall(role.validate, nil)
    t.assert(ok, ('validate accepts no entry, got: %s'):format(tostring(err)))
end

-- test_validate_accepts_an_empty_entry checks that the core hands an
-- entry declaring no parameters as an empty table, and that it is
-- accepted.
function g.test_validate_accepts_an_empty_entry()
    local ok, err = pcall(role.validate, {})
    t.assert(ok, ('validate accepts an empty entry, got: %s'):format(tostring(err)))
end

-- Each row of ENTRIES is one test: test_validate_refuses_<row> checks
-- that validate rejects it with the fixed message, raised plain rather
-- than as a box.error.
for _, c in ipairs(ENTRIES) do
    g['test_validate_refuses_' .. c.name] = function()
        local ok, err = pcall(role.validate, c.entry)
        t.assert(not ok, 'validate must refuse an entry carrying a parameter')
        t.assert_equals(err, REJECT_MSG)
    end
end
