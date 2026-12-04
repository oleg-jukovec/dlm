--- The argument contract of the published GC collector, the entry a
--- garbage-collection task names as its `process_expired_tuple`: the
--- hand-over it receives is the space the task points at and a row
--- carrying a lock name, the validators run before any storage access,
--- so every out-of-contract hand-over is answered here with
--- DLM_ILLEGAL_PARAMS and every accepted shape is not. The task's own
--- args configure its predicate and never this entry, so no row of
--- either table turns on them.
---
--- Pure Lua: no box.cfg. What a booted instance does with a row the
--- collector decides is pinned by the GC collector suite.
local t = require('luatest')

local dlm = require('dlm')

local contract = require('test.unit.contract_fixture')

local g = t.group('dlm_collect_expired_contract')

local MAX_NAME = string.rep('n', 255)

-- REJECTS is the hand-over contract read backwards: each row is one call
-- the collector must refuse. `argc` is the argument count the call
-- carries, so an explicit nil stays an argument.
local REJECTS = {
    {name = 'no_arguments', args = {}, argc = 0},
    {name = 'space_missing', args = {nil, {}, {'k'}}, argc = 3},
    {name = 'space_a_table', args = {{}, {}, {'k'}}, argc = 3},
    {name = 'space_a_boolean', args = {false, {}, {'k'}}, argc = 3},
    {name = 'row_missing', args = {'dlm_locks', {}, nil}, argc = 3},
    {name = 'row_a_string', args = {'dlm_locks', {}, 'k'}, argc = 3},
    {name = 'row_a_number', args = {'dlm_locks', {}, 42}, argc = 3},
    {name = 'row_name_missing', args = {'dlm_locks', {}, {}}, argc = 3},
    {name = 'row_name_a_number', args = {'dlm_locks', {}, {42}}, argc = 3},
    {name = 'row_name_empty', args = {'dlm_locks', {}, {''}}, argc = 3},
    {name = 'row_name_too_long', args = {'dlm_locks', {}, {string.rep('n', 256)}}, argc = 3},
}

-- Each row of REJECTS is one test: test_collect_expired_rejects_<row> checks
-- that the hand-over is refused as an argument.
for _, c in ipairs(REJECTS) do
    g['test_collect_expired_rejects_' .. c.name] = function()
        contract.assert_illegal(dlm.collect_expired, unpack(c.args, 1, c.argc))
    end
end

-- ACCEPTED is the same contract read forwards: each row is a hand-over
-- shape the validators let through. At this level storage is not
-- configured, so the answer is the core's, never a dlm kind.
local ACCEPTED = {
    {name = 'a_named_space', args = {'dlm_locks', {}, {'k'}}, argc = 3},
    {name = 'a_numbered_space', args = {512, {}, {'k'}}, argc = 3},
    {name = 'no_task_args', args = {'dlm_locks', nil, {'k'}}, argc = 3},
    {name = 'task_args_it_ignores', args = {'dlm_locks', {time_create_field = 'acquired_at'}, {'k'}},
     argc = 3},
    {name = 'the_longest_name', args = {'dlm_locks', {}, {MAX_NAME}}, argc = 3},
}

-- Each row of ACCEPTED is one test: test_collect_expired_accepts_<row> checks
-- that the answer for it is not a dlm argument refusal.
for _, c in ipairs(ACCEPTED) do
    g['test_collect_expired_accepts_' .. c.name] = function()
        t.assert_equals(contract.raised_kind(dlm.collect_expired, unpack(c.args, 1, c.argc)), nil,
                        'an accepted hand-over is not refused as an argument')
    end
end
