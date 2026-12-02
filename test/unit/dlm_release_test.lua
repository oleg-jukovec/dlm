--- The argument contract of the published `dlm.release`, driven through
--- `require('dlm')`: the validators run before any storage access, so
--- every out-of-contract argument is answered here with
--- DLM_ILLEGAL_PARAMS and every accepted shape is not. A nil or NULL
--- token is accepted on purpose: fencing answers it, not the validator.
---
--- Pure Lua: no box.cfg.
local t = require('luatest')
local msgpack = require('msgpack')

local dlm = require('dlm')

local contract = require('test.unit.contract_fixture')

local g = t.group('dlm_release_contract')

local MAX_NAME = string.rep('n', 255)
local MAX_TOKEN = string.rep('t', 255)

-- REJECTS is the argument contract read backwards: each row is one call
-- dlm.release must refuse. `argc` is the argument count the call
-- carries, so an explicit nil stays an argument.
local REJECTS = {
    {name = 'no_arguments',   args = {}, argc = 0},
    {name = 'one_argument',   args = {'k'}, argc = 1},
    {name = 'three_arguments', args = {'k', 'T', 'extra'}, argc = 3},
    {name = 'name_missing',   args = {nil, 'T'}, argc = 2},
    {name = 'name_a_number',  args = {42, 'T'}, argc = 2},
    {name = 'name_empty',     args = {'', 'T'}, argc = 2},
    {name = 'name_too_long',  args = {string.rep('n', 256), 'T'}, argc = 2},
    {name = 'token_a_number', args = {'k', 7}, argc = 2},
    {name = 'token_empty',    args = {'k', ''}, argc = 2},
    {name = 'token_too_long', args = {'k', string.rep('t', 256)}, argc = 2},
    {name = 'token_a_boolean', args = {'k', true}, argc = 2},
    {name = 'token_a_table',  args = {'k', {}}, argc = 2},
}

-- Each row of REJECTS is one test: test_release_rejects_<row> checks
-- that dlm.release answers DLM_ILLEGAL_PARAMS for it.
for _, c in ipairs(REJECTS) do
    g['test_release_rejects_' .. c.name] = function()
        contract.assert_illegal(dlm.release, unpack(c.args, 1, c.argc))
    end
end

-- ACCEPTED is the same contract read forwards: each row is an argument
-- shape the validators let through. At this level storage is not
-- configured, so the answer is the core's, never a dlm kind.
local ACCEPTED = {
    {name = 'a_string_token', args = {'k', 'T'}, argc = 2},
    {name = 'a_nil_token', args = {'k', nil}, argc = 2},
    {name = 'a_wire_null_token', args = {'k', msgpack.NULL}, argc = 2},
    {name = 'the_longest_name', args = {MAX_NAME, 'T'}, argc = 2},
    {name = 'the_longest_token', args = {'k', MAX_TOKEN}, argc = 2},
}

-- Each row of ACCEPTED is one test: test_release_accepts_<row> checks
-- that the answer for it is not a dlm argument refusal.
for _, c in ipairs(ACCEPTED) do
    g['test_release_accepts_' .. c.name] = function()
        t.assert_equals(contract.raised_kind(dlm.release, unpack(c.args, 1, c.argc)), nil,
                        'an accepted argument shape is not refused as an argument')
    end
end
