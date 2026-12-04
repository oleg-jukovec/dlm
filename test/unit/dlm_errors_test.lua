--- The published error contract: the six kind pairs and the rule they
--- are built by, the classifier, the raising constructor, and the three
--- audits that keep both halves dlm's own - against the running build's
--- error registry, and out of the sources as restated literals.
---
--- Pure Lua: box.error works before box.cfg, and it is the same object
--- a stored-function body raises.
local t = require('luatest')
local fio = require('fio')

local errors = require('dlm.errors')

local contract = require('test.unit.contract_fixture')

local g = t.group('dlm_errors')

local KINDS = contract.KINDS

local TYPE_PREFIX = 'DLM_'
-- The dlm half of the code space, so the decimals below read as the base
-- plus a position.
local CODE_BASE = 0x444C4D
-- The positions dlm promises to stay inside: the code the wire carries
-- is a uint32 that wraps at 2^32.
local ORDINAL_CEILING = 64

-- The pairs as a caller, a log line, a metric label or a connector reads
-- them. This file is the one source allowed to write a published half
-- down, because pinning the decimals is its whole job.
local PUBLISHED = {
    {name = 'illegal_params',  type = 'DLM_ILLEGAL_PARAMS',  code = 4475982},
    {name = 'in_use',          type = 'DLM_IN_USE',          code = 4475983},
    {name = 'not_found',       type = 'DLM_NOT_FOUND',       code = 4475984},
    {name = 'stale_token',     type = 'DLM_STALE_TOKEN',     code = 4475985},
    {name = 'not_initialized', type = 'DLM_NOT_INITIALIZED', code = 4475986},
    {name = 'read_only',       type = 'DLM_READ_ONLY',       code = 4475987},
}

-- Each row of PUBLISHED is one test: test_the_<row>_kind_carries_its_published_pair
-- checks that the kind answers the name and the number it publishes.
for _, c in ipairs(PUBLISHED) do
    g['test_the_' .. c.name .. '_kind_carries_its_published_pair'] = function()
        local kind = errors[c.name:upper()]
        t.assert_type(kind, 'table', ('kind %s must be exposed'):format(c.name))
        t.assert_equals(kind.type, c.type)
        t.assert_equals(kind.code, c.code)
    end
end

-- test_the_module_exposes_only_its_published_parts checks that the
-- published classification surface is six kind tables and two helpers,
-- with no half published on its own and no global left behind.
function g.test_the_module_exposes_only_its_published_parts()
    local exposed = {}
    for name, value in pairs(errors) do
        exposed[name] = type(value)
    end
    t.assert_equals(exposed, {
        ILLEGAL_PARAMS = 'table',
        IN_USE = 'table',
        NOT_FOUND = 'table',
        STALE_TOKEN = 'table',
        NOT_INITIALIZED = 'table',
        READ_ONLY = 'table',
        new = 'function',
        is = 'function',
    }, 'the module exposes the six kinds and the two helpers')
    t.assert(rawget(_G, 'dlm') == nil, 'requiring the error module adds no dlm global')
    t.assert(rawget(_G, 'errors') == nil, 'requiring the error module adds no errors global')
end

-- test_a_kind_publishes_exactly_its_two_halves checks that a kind table
-- is the one place its pair lives: type and code, nothing else.
function g.test_a_kind_publishes_exactly_its_two_halves()
    local shaped = {}
    for kind_name, kind in pairs(KINDS) do
        local fields = {}
        for field in pairs(kind) do
            fields[#fields + 1] = field
        end
        table.sort(fields)
        shaped[kind_name] = fields
    end
    local wrong = {}
    for kind_name, fields in pairs(shaped) do
        if #fields ~= 2 or fields[1] ~= 'code' or fields[2] ~= 'type' then
            wrong[#wrong + 1] = kind_name
        end
    end
    t.assert_equals(wrong, {}, 'every kind carries its two halves and nothing else')
end

-- test_the_kinds_follow_the_naming_rule checks that every kind is
-- namespaced by construction: the name is the Lua kind under one prefix,
-- the code is the base plus a distinct position inside the range the wire
-- keeps.
function g.test_the_kinds_follow_the_naming_rule()
    local seen, wrong = {}, {}
    for kind_name, kind in pairs(KINDS) do
        if kind.type ~= TYPE_PREFIX .. kind_name then
            wrong[#wrong + 1] = ('%s is not named under the prefix'):format(kind.type)
        end
        local ordinal = kind.code - CODE_BASE
        if ordinal % 1 ~= 0 or ordinal < 1 or ordinal > ORDINAL_CEILING then
            wrong[#wrong + 1] = ('%s sits outside the position range'):format(kind_name)
        elseif seen[ordinal] ~= nil then
            wrong[#wrong + 1] = ('%s and %s share a position'):format(seen[ordinal], kind_name)
        end
        seen[ordinal] = kind_name
    end
    t.assert_equals(wrong, {}, 'every kind follows the naming rule')
end

-- test_a_caller_classifies_from_the_published_halves checks that the two
-- halves carry everything a consumer needs: an answer is recognized from
-- a pair assembled out of the kind's own name and number.
function g.test_a_caller_classifies_from_the_published_halves()
    local unclassified = {}
    for kind_name, kind in pairs(KINDS) do
        local ok, err = pcall(errors.new, kind, 'a raised answer')
        if ok or not errors.is(err, {type = kind.type, code = kind.code}) then
            unclassified[#unclassified + 1] = kind_name
        end
    end
    t.assert_equals(unclassified, {}, 'every kind classifies from its published halves')
end

-- Each row of PUBLISHED is one test: test_new_raises_<row>_as_a_box_error
-- checks that the constructor raises that kind as a box custom error a
-- caller classifies as itself.
for _, c in ipairs(PUBLISHED) do
    g['test_new_raises_' .. c.name .. '_as_a_box_error'] = function()
        local kind = errors[c.name:upper()]
        local ok, err = pcall(errors.new, kind, 'a raised answer')
        t.assert(not ok, 'errors.new must raise')
        contract.assert_pair(err, kind)
        t.assert_equals(err.base_type, 'CustomError',
                        'a raised kind is a box custom error')
    end
end

local FOREIGN_PAIRS = {
    {name = 'a_dlm_name_over_a_foreign_number', swap = 'number'},
    {name = 'a_core_name_over_a_dlm_number', swap = 'name'},
}

-- Each row of FOREIGN_PAIRS is one test: test_is_refuses_<row> checks that
-- a foreign error wearing one half of a dlm pair classifies as no dlm kind.
for _, c in ipairs(FOREIGN_PAIRS) do
    g['test_is_refuses_' .. c.name] = function()
        local refused = {}
        for kind_name, kind in pairs(KINDS) do
            local lookalike
            if c.swap == 'number' then
                lookalike = box.error.new({type = kind.type, code = 1, message = 'half a pair'})
            else
                lookalike = box.error.new({type = 'ClientError', code = kind.code,
                                           message = 'half a pair'})
            end
            if errors.is(lookalike, kind) then
                refused[#refused + 1] = kind_name
            end
        end
        t.assert_equals(refused, {}, 'a half pair is not a dlm answer')
    end
end

local JUNK_VALUES = {
    {name = 'a_string_value',        value = 'a string'},
    {name = 'a_number_value',        value = 42},
    {name = 'a_boolean_value',       value = true},
    {name = 'an_empty_table_value',  value = {}},
}

-- Each row of JUNK_VALUES is one test: test_is_refuses_<row> checks that
-- errors.is answers false for a value that cannot carry a pair, without
-- indexing it.
for _, c in ipairs(JUNK_VALUES) do
    g['test_is_refuses_' .. c.name] = function()
        t.assert(not errors.is(c.value, errors.IN_USE),
                 'a value that cannot carry the pair classifies as no kind')
    end
end

-- test_is_refuses_a_nil_value checks that errors.is answers false for a
-- missing error.
function g.test_is_refuses_a_nil_value()
    t.assert(not errors.is(nil, errors.IN_USE), 'no error classifies as no kind')
end

-- test_the_retired_pair_is_foreign checks that the pair dlm published
-- before it owned its namespace - the bare Lua kind name and the bare
-- position - classifies as no dlm kind in either direction. The retired
-- halves are spelled from the live kinds, so no retired name comes back
-- as a literal.
function g.test_the_retired_pair_is_foreign()
    local matched = {}
    for kind_name, kind in pairs(KINDS) do
        local retired = box.error.new({type = kind_name, code = kind.code - CODE_BASE,
                                       message = 'the retired pair'})
        for other_name, other in pairs(KINDS) do
            if errors.is(retired, other) then
                matched[#matched + 1] = ('%s as %s'):format(kind_name, other_name)
            end
        end
    end
    t.assert_equals(matched, {}, 'the retired pair is foreign to every kind')
end

-- test_a_core_refusal_is_not_a_dlm_answer checks that a refusal the core
-- decides itself keeps the core own name and number, and that no dlm kind
-- claims it.
function g.test_a_core_refusal_is_not_a_dlm_answer()
    local probes = {
        function() box.func.definitely_not_there:call{} end,
        function() box.cfg{definitely_not_an_option = true} end,
    }
    local blurred = {}
    for _, probe in ipairs(probes) do
        local ok, err = pcall(probe)
        if ok or type(err) ~= 'cdata' or err.type:sub(1, #TYPE_PREFIX) == TYPE_PREFIX
           or err.code >= CODE_BASE then
            blurred[#blurred + 1] = tostring(ok and 'answered' or err.type)
        end
        for kind_name, kind in pairs(KINDS) do
            if ok or errors.is(err, kind) then
                blurred[#blurred + 1] = ('a core refusal classifies as %s'):format(kind_name)
            end
        end
    end
    t.assert_equals(blurred, {}, 'a core refusal carries the core own pair')
end

-- test_no_dlm_half_lies_in_the_core_registry checks that neither half of
-- a published pair collides with the error registry of whatever Tarantool
-- runs the suite: the core owns no name under dlm's prefix and no number
-- dlm uses, and every dlm code sits above the highest number it reached.
function g.test_no_dlm_half_lies_in_the_core_registry()
    local core_names, core_numbers, highest, walked = {}, {}, 0, 0
    for name, value in pairs(box.error) do
        if type(value) == 'number' then
            walked = walked + 1
            core_names[name] = true
            core_numbers[value] = name
            if value > highest then
                highest = value
            end
        end
    end
    local blurred = {}
    if walked == 0 or core_names.ILLEGAL_PARAMS == nil then
        blurred[#blurred + 1] = 'the walk read no core error constants'
    end
    for name in pairs(core_names) do
        if name:sub(1, #TYPE_PREFIX) == TYPE_PREFIX then
            blurred[#blurred + 1] = ('the core owns %s'):format(name)
        end
    end
    for kind_name, kind in pairs(KINDS) do
        if core_names[kind.type] ~= nil or core_numbers[kind.code] ~= nil
           or kind.code <= highest then
            blurred[#blurred + 1] = ('the core reaches %s'):format(kind_name)
        end
    end
    t.assert_equals(blurred, {}, 'neither dlm half collides with the core registry')
end

-- The one source allowed to write a published half down as a literal.
local PINNED_BY_LITERALS = 'test/unit/dlm_errors_test.lua'

-- The Lua sources the two sweeps below read: the module and the suites.
local function module_and_suite_sources()
    local root = contract.repo_root()
    local found = {}
    for _, subtree in ipairs({'dlm', 'test'}) do
        for _, path in ipairs(contract.lua_sources_below(fio.pathjoin(root, subtree))) do
            found[#found + 1] = path
        end
    end
    return found
end

-- test_no_source_quotes_a_retired_kind_name checks that the rename into
-- dlm's own namespace is complete: no Lua source under dlm/ or test/
-- quotes a bare kind name, which is an error type outside that namespace.
function g.test_no_source_quotes_a_retired_kind_name()
    local needles = {}
    for kind_name in pairs(KINDS) do
        needles["'" .. kind_name .. "'"] = kind_name
        needles['"' .. kind_name .. '"'] = kind_name
    end
    local sources = module_and_suite_sources()
    local quoted = {}
    for _, path in ipairs(sources) do
        local source = contract.read_source(path)
        for needle, kind_name in pairs(needles) do
            if source:find(needle, 1, true) ~= nil then
                quoted[#quoted + 1] = ('%s quotes %s'):format(path, kind_name)
            end
        end
    end
    t.assert(#sources >= 10, ('the sweep must read the module and the suites, read %d')
                 :format(#sources))
    t.assert_equals(quoted, {}, 'no source quotes a retired kind name')
end

-- test_no_other_source_restates_a_published_half checks that the module
-- stays the only place a published half is written down: no Lua source
-- under dlm/ or test/ outside the pin above carries a published type
-- string or a published code number, so anything expecting an answer
-- reads both halves from the module.
function g.test_no_other_source_restates_a_published_half()
    local needles = {}
    for _, kind in pairs(KINDS) do
        needles["'" .. kind.type .. "'"] = kind.type
        needles['"' .. kind.type .. '"'] = kind.type
        needles[tostring(kind.code)] = kind.code
    end
    local restated = {}
    for _, path in ipairs(module_and_suite_sources()) do
        if path:sub(-#PINNED_BY_LITERALS) ~= PINNED_BY_LITERALS then
            local source = contract.read_source(path)
            for needle, half in pairs(needles) do
                if source:find(needle, 1, true) ~= nil then
                    restated[#restated + 1] = ('%s restates %s'):format(path, half)
                end
            end
        end
    end
    t.assert_equals(restated, {}, 'no other source restates a published half')
end
