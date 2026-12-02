--- The argument contract of the published `dlm.acquire`, driven through
--- `require('dlm')`: the validators run before any storage access, so
--- every out-of-contract argument is answered here with
--- DLM_ILLEGAL_PARAMS and every accepted shape is not. What a granted
--- lock looks like is pinned on the wire, where storage exists.
---
--- Pure Lua: no box.cfg.
local t = require('luatest')
local msgpack = require('msgpack')

local dlm = require('dlm')

local contract = require('test.unit.contract_fixture')

local g = t.group('dlm_acquire_contract')

local MAX_NAME = string.rep('n', 255)
local MAX_TOKEN = string.rep('t', 255)

-- A wire NULL keeps its key and compares equal to nil, so the options
-- argument and its values are read by type: these rows carry one.
local NULL_OPTIONS = msgpack.decode(msgpack.encode({token = msgpack.NULL}))

-- REJECTS is the argument contract read backwards: each row is one
-- call dlm.acquire must refuse. `argc` is the argument count the call
-- carries, so an explicit nil stays an argument.
local REJECTS = {
    {name = 'no_arguments',       args = {}, argc = 0},
    {name = 'one_argument',       args = {'k'}, argc = 1},
    {name = 'four_arguments',     args = {'k', 30, {token = 'T'}, 'extra'}, argc = 4},
    {name = 'name_missing',       args = {nil, 30}, argc = 2},
    {name = 'name_a_number',      args = {42, 30}, argc = 2},
    {name = 'name_a_boolean',     args = {true, 30}, argc = 2},
    {name = 'name_empty',         args = {'', 30}, argc = 2},
    {name = 'name_too_long',      args = {string.rep('n', 256), 30}, argc = 2},
    {name = 'ttl_missing',        args = {'k', nil}, argc = 2},
    {name = 'ttl_below_the_floor', args = {'k', 0}, argc = 2},
    {name = 'ttl_negative',       args = {'k', -1}, argc = 2},
    {name = 'ttl_fractional',     args = {'k', 30.5}, argc = 2},
    {name = 'ttl_a_string',       args = {'k', '30'}, argc = 2},
    {name = 'ttl_a_boolean',      args = {'k', true}, argc = 2},
    {name = 'ttl_not_a_number',   args = {'k', 0 / 0}, argc = 2},
    {name = 'ttl_infinite',       args = {'k', 1 / 0}, argc = 2},
    {name = 'options_a_token_string', args = {'k', 30, 'T1'}, argc = 3},
    {name = 'options_a_long_string',  args = {'k', 30, string.rep('t', 256)}, argc = 3},
    {name = 'options_an_empty_string', args = {'k', 30, ''}, argc = 3},
    {name = 'options_a_number',   args = {'k', 30, 7}, argc = 3},
    {name = 'options_a_boolean',  args = {'k', 30, true}, argc = 3},
    {name = 'options_a_function', args = {'k', 30, print}, argc = 3},
    {name = 'options_a_wire_null', args = {'k', 30, msgpack.NULL}, argc = 3},
    {name = 'options_key_mistyped', args = {'k', 30, {tiemout = 5}}, argc = 3},
    {name = 'options_key_unknown', args = {'k', 30, {foo = 1}}, argc = 3},
    {name = 'options_key_wrong_case', args = {'k', 30, {Token = 'T1'}}, argc = 3},
    {name = 'options_array_part', args = {'k', 30, {'token'}}, argc = 3},
    {name = 'options_numeric_key', args = {'k', 30, {[2] = 5}}, argc = 3},
    {name = 'options_boolean_key', args = {'k', 30, {[true] = 5}}, argc = 3},
    {name = 'token_a_number',     args = {'k', 30, {token = 5}}, argc = 3},
    {name = 'token_empty',        args = {'k', 30, {token = ''}}, argc = 3},
    {name = 'token_too_long',     args = {'k', 30, {token = string.rep('t', 256)}}, argc = 3},
    {name = 'token_a_boolean',    args = {'k', 30, {token = true}}, argc = 3},
    {name = 'token_a_table',      args = {'k', 30, {token = {}}}, argc = 3},
    {name = 'token_a_wire_null',  args = {'k', 30, NULL_OPTIONS}, argc = 3},
    {name = 'timeout_negative',   args = {'k', 30, {timeout = -1}}, argc = 3},
    {name = 'timeout_fractional', args = {'k', 30, {timeout = 0.5}}, argc = 3},
    {name = 'timeout_a_string',   args = {'k', 30, {timeout = '30'}}, argc = 3},
    {name = 'timeout_a_boolean',  args = {'k', 30, {timeout = true}}, argc = 3},
    {name = 'timeout_not_a_number', args = {'k', 30, {timeout = 0 / 0}}, argc = 3},
    {name = 'timeout_infinite',   args = {'k', 30, {timeout = 1 / 0}}, argc = 3},
    {name = 'timeout_a_wire_null', args = {'k', 30, {timeout = msgpack.NULL}}, argc = 3},
}

-- Each row of REJECTS is one test: test_acquire_rejects_<row> checks
-- that dlm.acquire answers DLM_ILLEGAL_PARAMS for it.
for _, c in ipairs(REJECTS) do
    g['test_acquire_rejects_' .. c.name] = function()
        contract.assert_illegal(dlm.acquire, unpack(c.args, 1, c.argc))
    end
end

-- ACCEPTED is the same contract read forwards: each row is an argument
-- shape the validators let through. At this level storage is not
-- configured, so the answer is the core's, never a dlm kind.
local ACCEPTED = {
    {name = 'omitted_options', args = {'k', 30}, argc = 2},
    {name = 'explicit_nil_options', args = {'k', 30, nil}, argc = 3},
    {name = 'empty_options', args = {'k', 30, {}}, argc = 3},
    {name = 'the_longest_name', args = {MAX_NAME, 30}, argc = 2},
    {name = 'the_floor_ttl', args = {'k', 1}, argc = 2},
    {name = 'a_ttl_above_the_floor', args = {'k', 24 * 3600}, argc = 2},
    {name = 'the_longest_token', args = {'k', 30, {token = MAX_TOKEN}}, argc = 3},
    {name = 'a_timeout_of_zero', args = {'k', 30, {timeout = 0}}, argc = 3},
    {name = 'a_timeout_above_the_floor', args = {'k', 30, {timeout = 2 ^ 40}}, argc = 3},
}

-- Each row of ACCEPTED is one test: test_acquire_accepts_<row> checks
-- that the answer for it is not a dlm argument refusal.
for _, c in ipairs(ACCEPTED) do
    g['test_acquire_accepts_' .. c.name] = function()
        t.assert_equals(contract.raised_kind(dlm.acquire, unpack(c.args, 1, c.argc)), nil,
                        'an accepted argument shape is not refused as an argument')
    end
end
