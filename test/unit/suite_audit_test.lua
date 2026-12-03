--- The suite doctrine, read back off the tree: what a suite may drive,
--- what it may not reach for, and how its names, comments and body shape
--- are held to it. The refused list and its exemptions live in this file,
--- and CONTRIBUTING.md points here from its Writing tests rules instead of
--- copying them; the last case checks that the pointer stands.
---
--- Pure Lua: no box.cfg, no boot. The tree is read as text.
local t = require('luatest')
local fio = require('fio')

local contract = require('test.unit.contract_fixture')

local g = t.group('suite_audit')

local TEST_DIR = fio.pathjoin(contract.repo_root(), 'test')
local CONTRIBUTING = fio.pathjoin(contract.repo_root(), 'CONTRIBUTING.md')

-- This file carries every refused pattern as text, because naming them is
-- how they get refused, so it reads the rest of the tree and not itself.
local SELF = 'suite_audit_test.lua'

-- The one file allowed to reach the loader: the stand-in for the metrics
-- module observes a dependency boundary no booted Tarantool can be driven
-- into, and putting that stand-in in place is its whole job.
local STAND_IN = 'metrics_degradation_test.lua'
local STAND_IN_ALLOWED = {'package.loaded', 'package.loaders'}

-- What the applier writes and what the documented examples show are not dlm
-- state, so `fixture.read_file` and `fixture.count_lines` over captured boot
-- output and the README example extraction are the allowed readings. The
-- entries below that name a log line standing in for a published answer,
-- `count_log_lines` among them, are refused because the substitution is the
-- reach, whatever file the line comes from.

-- What no suite may reach for, one line per pattern, with what it hides.
local BANNED = {
    {pattern = 'box.space', hides = 'lock state read behind the API, schema rows included'},
    {pattern = "require('dlm.core')", hides = 'a module that is not the published surface'},
    {pattern = "require('dlm.metrics')", hides = 'a module that is not the published surface'},
    {pattern = "require('dlm.version')", hides = 'the published version read from inside it'},
    {pattern = 'rawset(', hides = 'process state replaced to reach a branch'},
    {pattern = 'rawget(box', hides = 'process state saved in order to be replaced'},
    {pattern = 'package.loaded', hides = 'module identity replaced'},
    {pattern = 'package.loaders', hides = 'module identity replaced'},
    {pattern = 'row_present', hides = 'a stored row standing in for an answer'},
    {pattern = 'row_of', hides = 'a stored row standing in for an answer'},
    {pattern = 'lease_deadline', hides = 'the clock a row carries standing in for a verdict'},
    {pattern = 'dead_prefix_is_clear', hides = 'an index read standing in for a verdict'},
    {pattern = 'wait_row_present', hides = 'a stored row standing in for an answer'},
    {pattern = 'wait_row_gone', hides = 'a stored row standing in for an answer'},
    {pattern = 'surface_state', hides = 'schema introspection standing in for an answer'},
    {pattern = 'stored_functions', hides = 'schema introspection standing in for an answer'},
    {pattern = 'space_stub', hides = 'a fake space answering for the engine'},
    {pattern = 'expiry_space_stub', hides = 'a fake space answering for the engine'},
    {pattern = 'data_holds', hides = 'a byte pattern standing in for an answer'},
    {pattern = 'registration_passes', hides = 'an INFO line standing in for an answer'},
    {pattern = 'count_log_lines', hides = 'an INFO line standing in for an answer'},
    {pattern = 'dlm role applied', hides = 'an INFO line standing in for an answer'},
    {pattern = 'dlm role validated', hides = 'an INFO line standing in for an answer'},
    {pattern = 'dlm role stopped', hides = 'an INFO line standing in for an answer'},
    {pattern = 'schema and functions come by replication', hides = 'an INFO line standing in for an answer'},
    {pattern = 'os.execute', hides = 'a shell command doing what a test should drive'},
    {pattern = 'io.popen', hides = 'a shell command doing what a test should drive'},
    {pattern = '.xlog', hides = 'a data file read in place of an answer'},
    {pattern = '.snap', hides = 'a data file read in place of an answer'},
    {pattern = 'watcher_rule', hides = 'a hole in the public surface kept for the suite'},
    {pattern = 'install_gc_hook', hides = 'a hole in the public surface kept for the suite'},
}

-- An assignment to a box field or slot replaces process state to reach a
-- branch, which no suite may do.
local REFUSED_BOX_WRITES = {
    'box%.[%w_]+%s*=[^=]',
    'box%[[^]]-%]%s*=[^=]',
}

-- The sources of every file the audit reads.
local function suite_sources()
    local found = {}
    for _, path in ipairs(contract.lua_sources_below(TEST_DIR)) do
        if path:sub(-#SELF) ~= SELF then
            found[#found + 1] = path
        end
    end
    return found
end

-- holds_value answers whether list carries value.
local function holds_value(list, value)
    for _, item in ipairs(list) do
        if item == value then
            return true
        end
    end
    return false
end

-- test_no_banned_pattern_appears checks that no file under test/ reaches
-- past the published surface, the two fixtures included.
function g.test_no_banned_pattern_appears()
    local reached = {}
    for _, path in ipairs(suite_sources()) do
        for _, line in ipairs(contract.read_source(path):split('\n')) do
            for _, entry in ipairs(BANNED) do
                local allowed = path:sub(-#STAND_IN) == STAND_IN
                    and holds_value(STAND_IN_ALLOWED, entry.pattern)
                if not allowed and line:find(entry.pattern, 1, true) ~= nil then
                    reached[#reached + 1] = ('%s reaches %s'):format(path, entry.pattern)
                end
            end
        end
    end
    t.assert_equals(reached, {}, 'no suite reaches a refused pattern')
end

-- test_no_suite_writes_a_box_field checks that no suite replaces part of
-- box in order to reach a branch.
function g.test_no_suite_writes_a_box_field()
    local reached = {}
    for _, path in ipairs(suite_sources()) do
        for _, line in ipairs(contract.read_source(path):split('\n')) do
            for _, pattern in ipairs(REFUSED_BOX_WRITES) do
                if line:match(pattern) ~= nil then
                    reached[#reached + 1] = ('%s writes %s'):format(path, line:match('^%s*(.-)%s*$'))
                end
            end
        end
    end
    t.assert_equals(reached, {}, 'no suite writes a box field')
end

-- A written test name, a generated family prefix and a case-table row name
-- together spell one expectation: lowercase words, and no `_and_`, because
-- two clauses are two cases.
local WRITTEN_SHAPE = '^test_[a-z0-9_]+$'
local FAMILY_SHAPE = '^test_[a-z0-9_]*_$'
local ROW_SHAPE = '^[a-z0-9_]+$'

-- The lines that open a written test, a generated family, and the loop a
-- generated family runs over a case table.
local WRITTEN_TEST = '^function [%w_]+%.(test[%w_]*)%('
local FAMILY_TEST = "^%s*[%w_]+%['(test[%w_]*)'%s*%.%."
local FAMILY_LOOP = '^for _, [%w_]+ in ipairs%(([A-Z0-9_]+)%) do$'

-- states_one_case answers whether a name is lowercase words and carries no
-- `_and_`.
local function states_one_case(name, shape)
    return name:match(shape) ~= nil and name:find('_and_', 1, true) == nil
end

-- case_row_names lists the name of every row of the case table a generated
-- family runs over, read from that table's definition.
local function case_row_names(lines, table_name)
    local names, inside = {}, false
    for _, line in ipairs(lines) do
        if not inside then
            inside = line == ('local %s = {'):format(table_name)
        elseif line == '}' then
            break
        else
            local row = line:match("%{%s*name = '([^']*)'")
            if row ~= nil then
                names[#names + 1] = row
            end
        end
    end
    return names
end

-- test_every_test_name_states_one_case checks that every written test name,
-- generated family prefix and case-table row name is one lowercase clause.
function g.test_every_test_name_states_one_case()
    local shaped = {}
    for _, path in ipairs(suite_sources()) do
        local lines = contract.read_source(path):split('\n')
        for number, line in ipairs(lines) do
            local written = line:match(WRITTEN_TEST)
            if written ~= nil and not states_one_case(written, WRITTEN_SHAPE) then
                shaped[#shaped + 1] = ('%s names the test %s'):format(path, written)
            end
            local family = line:match(FAMILY_TEST)
            if family ~= nil then
                if not states_one_case(family, FAMILY_SHAPE) then
                    shaped[#shaped + 1] = ('%s names the family %s'):format(path, family)
                end
                local table_name = lines[number - 1] ~= nil and lines[number - 1]:match(FAMILY_LOOP)
                if table_name ~= nil then
                    for _, row in ipairs(case_row_names(lines, table_name)) do
                        if not states_one_case(row, ROW_SHAPE) then
                            shaped[#shaped + 1] = ('%s names the case %s'):format(path, row)
                        end
                    end
                end
            end
        end
    end
    t.assert_equals(shaped, {}, 'every test name states one case')
end

-- introduction_above gathers the comment block a test or a generated family
-- is introduced by: the comments of one block all describe what follows
-- them, and a generated family sits one line below the loop that opens it.
local function introduction_above(lines, number)
    local block = {}
    local at = number - 1
    if lines[at] ~= nil and lines[at]:match('^for ') ~= nil then
        at = at - 1
    end
    while at >= 1 do
        local line = lines[at]
        if line:match('^%s*$') ~= nil or line:match('^%s*%-%-') ~= nil then
            block[#block + 1] = line
            at = at - 1
        else
            break
        end
    end
    local text = {}
    for index = #block, 1, -1 do
        text[#text + 1] = block[index]
    end
    return table.concat(text, ' '):gsub('%-%-%s*', ' '):gsub('%s+', ' ')
end

-- test_every_test_is_introduced checks that a written test names itself in
-- the comment above it, a generated family is introduced by the comment
-- naming its prefix, and every suite says in its first line what it pins.
function g.test_every_test_is_introduced()
    local missing = {}
    for _, path in ipairs(suite_sources()) do
        local lines = contract.read_source(path):split('\n')
        if path:match('_test%.lua$') and lines[1]:sub(1, 4) ~= '--- ' then
            missing[#missing + 1] = ('%s has no header line'):format(path)
        end
        for number, line in ipairs(lines) do
            local written = line:match(WRITTEN_TEST)
            local family = line:match(FAMILY_TEST)
            if written ~= nil or family ~= nil then
                local introduction = introduction_above(lines, number)
                local marker = written ~= nil and ('%s checks that'):format(written) or family
                local named = introduction:find(marker, 1, true) ~= nil
                if not named then
                    missing[#missing + 1] = ('%s:%d is not introduced'):format(path, number)
                end
            end
        end
    end
    t.assert_equals(missing, {}, 'every test is introduced by a comment')
end

-- What counts as one expectation: t.assert*, and the fixture helpers that
-- bundle the halves of one published answer into a single assertion.
local ASSERTIONS = {
    't.assert', 'assert_illegal', 'assert_pair', 'assert_dlm_pair',
    'assert_wire_error', 'assert_core_error', 'call_error', 'call_core_error',
    'assert_installation_note',
}

-- states_an_expectation answers whether the line opens an assertion.
local function states_an_expectation(line)
    for _, needle in ipairs(ASSERTIONS) do
        if line:find(needle, 1, true) ~= nil then
            return true
        end
    end
    return false
end

-- body_range hands back the first line, the last line and the indentation
-- of the body of the test opened at line number.
local function body_range(lines, number)
    local indent = string.rep(' ', #lines[number]:match('^%s*'))
    for next_number = number + 1, #lines do
        if lines[next_number] == indent .. 'end' then
            return number + 1, next_number - 1, indent .. '    '
        end
    end
end

-- test_every_body_states_one_to_three_expectations_at_its_own_depth checks
-- that a case holds between one and three assertions, all at the body's own
-- indentation, so a loop only ever collects.
function g.test_every_body_states_one_to_three_expectations_at_its_own_depth()
    local misplaced = {}
    for _, path in ipairs(suite_sources()) do
        local lines = contract.read_source(path):split('\n')
        for number, line in ipairs(lines) do
            if line:match(WRITTEN_TEST) ~= nil or line:match(FAMILY_TEST) ~= nil then
                local from, to, body_indent = body_range(lines, number)
                if from == nil then
                    misplaced[#misplaced + 1] = ('%s:%d has no body end at its own indent')
                        :format(path, number)
                else
                    local counted = 0
                    for at = from, to do
                        if states_an_expectation(lines[at]) then
                            counted = counted + 1
                            if lines[at]:match('^%s*') ~= body_indent then
                                misplaced[#misplaced + 1] = ('%s:%d asserts below the body indent')
                                    :format(path, at)
                            end
                        end
                    end
                    if counted < 1 or counted > 3 then
                        misplaced[#misplaced + 1] = ('%s:%d states %d expectations')
                            :format(path, number, counted)
                    end
                end
            end
        end
    end
    t.assert_equals(misplaced, {}, 'every body states one to three expectations at its own depth')
end

-- test_every_integration_suite_drives_the_shared_harness checks that an
-- integration suite boots and calls through the cluster fixture rather than
-- carrying its own copy of the harness.
function g.test_every_integration_suite_drives_the_shared_harness()
    local detached = {}
    for _, path in ipairs(suite_sources()) do
        if path:match('/integration/[%w_]+_test%.lua$')
           and contract.read_source(path):find('test.integration.cluster_fixture', 1, true) == nil then
            detached[#detached + 1] = path
        end
    end
    t.assert_equals(detached, {}, 'every integration suite drives the cluster fixture')
end

-- test_no_helper_is_written_twice checks that a helper one file already has
-- is not re-invented by the next one.
function g.test_no_helper_is_written_twice()
    local owners, shared = {}, {}
    for _, path in ipairs(suite_sources()) do
        for _, line in ipairs(contract.read_source(path):split('\n')) do
            local helper = line:match('^local function ([%w_]+)')
            if helper ~= nil then
                if owners[helper] ~= nil and owners[helper] ~= path then
                    shared[#shared + 1] = ('%s is written by %s and by %s')
                        :format(helper, owners[helper], path)
                end
                owners[helper] = path
            end
        end
    end
    t.assert_equals(shared, {}, 'no helper is written by two files')
end

-- test_contributing_carries_the_writing_rules checks that the developer doc
-- carries the writing rules and sends the reader to this file for the refused
-- list, which is the one place that list and its exemptions are kept.
function g.test_contributing_carries_the_writing_rules()
    local doc = contract.read_source(CONTRIBUTING)
    t.assert_str_contains(doc, '## Writing tests', 'CONTRIBUTING must carry the writing rules')
    t.assert_str_contains(doc, 'BANNED', 'CONTRIBUTING must point at the refused list')
    local lines, unpointed = doc:split('\n'), {}
    for number, line in ipairs(lines) do
        local names_the_list = ('%s %s'):format(line, lines[number + 1] or '')
        if line:find('BANNED', 1, true) ~= nil
           and names_the_list:find(SELF, 1, true) == nil then
            unpointed[#unpointed + 1] = line
        end
    end
    t.assert_equals(unpointed, {}, 'the doc line naming the refused list names this file')
end
