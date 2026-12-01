--- Unit tests for dlm/errors.lua: the published kind pairs and the rule
--- they follow, the shape of what the module exposes, the claim that
--- neither half is one the core owns, the raising constructor, the
--- classifier, and the sweep that keeps a retired kind name and a
--- restated half out of the sources.
---
--- Pure Lua: box.error works before box.cfg here, and it is the same
--- object stored-function bodies and unit tests share.
local t = require('luatest')
local fio = require('fio')

local errors = require('dlm.errors')

local g = t.group('dlm_errors')

-- repo_root locates the checkout whose sources the sweep below reads,
-- from this file's path rather than from the cwd.
local function repo_root()
    local this_file = debug.getinfo(1, 'S').source:sub(2)
    if this_file:sub(1, 1) ~= '/' then
        this_file = fio.cwd() .. '/' .. this_file
    end
    local root = this_file:match('^(.*)/test/unit/.*$')
    if root == nil then
        error(('cannot find the repository root from %s'):format(this_file), 0)
    end
    return root
end

-- lua_files_below lists every .lua file below dir, recursively.
local function lua_files_below(dir)
    local found = {}
    for _, entry in ipairs(fio.listdir(dir)) do
        local path = fio.pathjoin(dir, entry)
        if fio.path.is_dir(path) then
            for _, nested in ipairs(lua_files_below(path)) do
                found[#found + 1] = nested
            end
        elseif entry:match('%.lua$') then
            found[#found + 1] = path
        end
    end
    return found
end

-- read_source reads a whole file.
local function read_source(path)
    local file = assert(io.open(path, 'r'))
    local content = file:read('a')
    assert(file:close())
    return content
end

local TYPE_PREFIX = 'DLM_'
-- dlm's half of the code space, written out here so a test reads as the
-- published number rather than as whatever the module happens to hold.
local CODE_BASE = 0x444C4D
-- The ordinal range dlm promises to stay inside: the `code` the wire
-- carries is a uint32 that wraps at 2^32.
local ORDINAL_CEILING = 64

-- kind_tables lists the entries dlm.errors exposes as kinds: the two
-- helpers are functions, so everything the module holds as a table is a
-- kind.
local function kind_tables()
    local found = {}
    for kind_name, kind in pairs(errors) do
        if type(kind) == 'table' then
            found[kind_name] = kind
        end
    end
    return found
end

-- test_kinds_carry_the_published_pairs checks that every kind answers
-- the exact pair it publishes: the name and the decimal number a caller,
-- a log line or a metric label reads.
function g.test_kinds_carry_the_published_pairs()
    local published = {
        ILLEGAL_PARAMS = {'DLM_ILLEGAL_PARAMS', 4475982},
        IN_USE = {'DLM_IN_USE', 4475983},
        NOT_FOUND = {'DLM_NOT_FOUND', 4475984},
        STALE_TOKEN = {'DLM_STALE_TOKEN', 4475985},
        NOT_INITIALIZED = {'DLM_NOT_INITIALIZED', 4475986},
        READ_ONLY = {'DLM_READ_ONLY', 4475987},
    }
    for kind_name, pair in pairs(published) do
        local kind = errors[kind_name]
        t.assert_type(kind, 'table', ('kind %s must exist'):format(kind_name))
        t.assert_equals(kind.type, pair[1], kind_name .. '.type')
        t.assert_equals(kind.code, pair[2], kind_name .. '.code')
    end
end

-- test_kinds_follow_the_naming_rule checks the rule the pairs are built
-- by, so that a kind added later is namespaced by construction: the type
-- is the Lua kind name with one prefix, and the code is the base plus a
-- distinct ordinal inside the range the wire's uint32 keeps.
function g.test_kinds_follow_the_naming_rule()
    local seen = {}
    for kind_name, kind in pairs(kind_tables()) do
        t.assert_equals(kind.type, TYPE_PREFIX .. kind_name,
                        ('a kind type must be its Lua name under the %q prefix')
                        :format(TYPE_PREFIX))
        local ordinal = kind.code - CODE_BASE
        t.assert(ordinal % 1 == 0 and ordinal >= 1 and ordinal <= ORDINAL_CEILING,
                 ('kind %s must sit at the base plus an ordinal of 1..%d, got %s')
                 :format(kind_name, ORDINAL_CEILING, tostring(kind.code)))
        t.assert(seen[ordinal] == nil,
                 ('ordinals must be distinct: %s and %s share %d')
                 :format(tostring(seen[ordinal]), kind_name, ordinal))
        seen[ordinal] = kind_name
    end
end

-- test_the_module_exposes_the_kinds_and_two_helpers checks the shape of
-- dlm.errors: the six kind tables and the two helpers, no namespaced
-- alias of a kind, no getter for the base, no table publishing a half on
-- its own, and no global left behind.
function g.test_the_module_exposes_the_kinds_and_two_helpers()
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
    }, 'dlm.errors exposes the six kinds and the two helpers')
    t.assert(rawget(_G, 'dlm') == nil, 'requiring dlm.errors adds no dlm global')
    t.assert(rawget(_G, 'errors') == nil, 'requiring dlm.errors adds no errors global')
end

-- test_each_kind_publishes_exactly_its_two_halves checks that a kind
-- table is the one place a half is published: it carries its `type` and
-- its `code` and nothing else, and no other table of the module repeats
-- one, which the sweep below enforces over the whole tree.
function g.test_each_kind_publishes_exactly_its_two_halves()
    for kind_name, kind in pairs(kind_tables()) do
        local fields = {}
        for field in pairs(kind) do
            fields[#fields + 1] = field
        end
        table.sort(fields)
        t.assert_equals(fields, {'code', 'type'},
                        ('kind %s carries its two halves and nothing else'):format(kind_name))
    end
end

-- test_a_caller_classifies_from_the_published_halves checks that the two
-- halves a kind publishes carry everything a consumer needs: an answer
-- raised by dlm is recognized from a pair assembled out of `kind.type`
-- and `kind.code`, not only from the kind table itself.
function g.test_a_caller_classifies_from_the_published_halves()
    for kind_name, kind in pairs(kind_tables()) do
        local ok, err = pcall(errors.new, kind, 'boom ' .. kind_name)
        t.assert(not ok, ('errors.new(%s) must raise'):format(kind_name))
        t.assert(errors.is(err, {type = kind.type, code = kind.code}),
                 ('a caller classifies %s from the published halves'):format(kind_name))
    end
end

-- test_no_dlm_half_lies_in_the_core_registry audits both halves against
-- the error registry of whatever Tarantool runs the suite: the core owns
-- no constant under dlm's prefix, no core constant is named like a dlm
-- type or numbered like a dlm code, and every dlm code sits above the
-- highest number the core has reached. A Tarantool that ever blurred the
-- two namespaces fails here instead of in a log line.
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
    t.assert(walked > 0 and core_names.ILLEGAL_PARAMS ~= nil,
             'the walk must read the core error constants')
    for name in pairs(core_names) do
        t.assert(name:sub(1, #TYPE_PREFIX) ~= TYPE_PREFIX,
                 ('the core owns a constant under dlm prefix: %s'):format(name))
    end
    for kind_name, kind in pairs(kind_tables()) do
        t.assert(core_names[kind.type] == nil,
                 ('the core owns a constant named %s'):format(kind.type))
        t.assert(core_numbers[kind.code] == nil,
                 ('the core numbers %s as %s, which dlm uses for %s')
                 :format(kind.code, tostring(core_numbers[kind.code]), kind_name))
        t.assert(kind.code > highest,
                 ('kind %s code %s must sit above the highest core number %d')
                 :format(kind_name, kind.code, highest))
    end
end

-- test_new_raises_a_classifiable_custom_error checks that errors.new
-- raises for every kind, that the raised object carries the published
-- pair and the message, that it is a box custom error, and that it
-- classifies as its own kind and as no other.
function g.test_new_raises_a_classifiable_custom_error()
    for kind_name, kind in pairs(kind_tables()) do
        local ok, err = pcall(errors.new, kind, 'boom ' .. kind_name)
        t.assert(not ok, ('errors.new(%s) must raise'):format(kind_name))
        t.assert_equals(err.type, kind.type)
        t.assert_equals(err.code, kind.code)
        t.assert_equals(err.base_type, 'CustomError',
                        ('a raised %s must be a box.error of the custom base type')
                        :format(kind_name))
        t.assert(err.message:find('boom', 1, true) ~= nil,
                 'the message must reach the raised object')
        t.assert(errors.is(err, kind),
                 ('errors.is must classify a raised %s'):format(kind_name))
        for other_name, other in pairs(kind_tables()) do
            if other ~= kind then
                t.assert(not errors.is(err, other),
                         ('a raised %s must not classify as %s')
                         :format(kind_name, other_name))
            end
        end
    end
end

-- test_the_retired_pair_is_foreign checks that an error carrying the pair
-- dlm published before it owned its namespace classifies as no dlm kind,
-- in either direction. The retired pair is the bare Lua kind name and the
-- bare ordinal, so it is spelled from the live kind rather than quoted:
-- the retired names must not come back as literals.
function g.test_the_retired_pair_is_foreign()
    for kind_name, kind in pairs(kind_tables()) do
        local retired_ordinal = kind.code - CODE_BASE
        local retired = box.error.new({
            type = kind_name,
            code = retired_ordinal,
            message = 'an error carrying the retired pair',
        })
        t.assert_equals(retired.type, kind_name,
                        'the retired name is the bare kind name')
        t.assert_equals(retired.code, retired_ordinal,
                        'the retired number is the bare ordinal')
        for _, other in pairs(kind_tables()) do
            t.assert(not errors.is(retired, other),
                     ('the retired %s/%s pair must classify as no dlm kind')
                     :format(kind_name, retired_ordinal))
        end
    end
end

-- test_no_source_quotes_a_retired_kind_name checks that the rename is
-- complete where it has to be: no Lua source under dlm/ or test/ carries
-- a quoted kind name, since a quoted name is an error type outside dlm's
-- namespace. The retired name is the Lua kind name, so the needles come
-- from the module instead of being quoted here.
function g.test_no_source_quotes_a_retired_kind_name()
    local needles = {}
    for kind_name in pairs(kind_tables()) do
        needles["'" .. kind_name .. "'"] = kind_name
        needles['"' .. kind_name .. '"'] = kind_name
    end
    local scanned = 0
    for _, subtree in ipairs({'dlm', 'test'}) do
        for _, path in ipairs(lua_files_below(fio.pathjoin(repo_root(), subtree))) do
            scanned = scanned + 1
            local source = read_source(path)
            for needle, kind_name in pairs(needles) do
                t.assert(source:find(needle, 1, true) == nil,
                         ('%s quotes the retired kind name %s')
                         :format(path, kind_name))
            end
        end
    end
    t.assert(scanned >= 10, ('the sweep must read the module and the suites, read %d')
             :format(scanned))
end

-- The one source allowed to write a published half down as a literal:
-- the test that pins the published pairs, whose whole job is the
-- literals.
local PINNED_BY_LITERALS = 'test/unit/dlm_errors_test.lua'

-- test_no_other_source_restates_a_published_half checks that the module
-- stays the only place a published half is written down: no Lua source
-- under dlm/ or test/ outside that pin carries a published type string
-- or a published code number, so anything expecting an answer reads both
-- halves from dlm. The needles come from the module, so they follow a
-- kind added or renamed there.
function g.test_no_other_source_restates_a_published_half()
    local needles = {}
    for _, kind in pairs(kind_tables()) do
        needles["'" .. kind.type .. "'"] = kind.type
        needles['"' .. kind.type .. '"'] = kind.type
        needles[tostring(kind.code)] = kind.code
    end
    local scanned = 0
    for _, subtree in ipairs({'dlm', 'test'}) do
        for _, path in ipairs(lua_files_below(fio.pathjoin(repo_root(), subtree))) do
            if path:sub(-#PINNED_BY_LITERALS) ~= PINNED_BY_LITERALS then
                scanned = scanned + 1
                local source = read_source(path)
                for needle, half in pairs(needles) do
                    t.assert(source:find(needle, 1, true) == nil,
                             ('%s restates the published half %s'):format(path, half))
                end
            end
        end
    end
    t.assert(scanned >= 10, ('the sweep must read the module and the suites, read %d')
             :format(scanned))
end

-- test_half_a_dlm_pair_is_not_a_dlm_answer checks the two ways a foreign
-- error can look like a dlm verdict: a dlm name over a number that is not
-- its own, and a core class name over a dlm number. errors.is matches the
-- whole pair, so both are refused.
function g.test_half_a_dlm_pair_is_not_a_dlm_answer()
    for _, kind in pairs(kind_tables()) do
        local lookalikes = {
            box.error.new({type = kind.type, code = 1,
                           message = 'a dlm name over a foreign number'}),
            box.error.new({type = 'ClientError', code = kind.code,
                           message = 'a core class name over a dlm number'}),
        }
        for _, lookalike in ipairs(lookalikes) do
            t.assert(not errors.is(lookalike, kind),
                     ('%s/%s is at best half of a dlm pair')
                     :format(lookalike.type, lookalike.code))
        end
    end
end

-- test_core_rejections_classify_as_no_dlm_kind_at_all checks refusals the
-- core decides itself: each reaches Lua with the core's own class name
-- and its own number, and none of the six kinds claims it. A core error
-- assembled in Lua from a core constant is not shaped like a core
-- refusal, so only refusals the core decided are used here.
function g.test_core_rejections_classify_as_no_dlm_kind_at_all()
    for _, probe in ipairs({
        function() box.space.definitely_not_there:select{} end,
        function() box.func.definitely_not_there:call{} end,
        function() box.cfg{definitely_not_an_option = true} end,
    }) do
        local ok, err = pcall(probe)
        t.assert(not ok, 'the core must refuse what it does not have')
        t.assert_equals(type(err), 'cdata',
                        'a core refusal reaches Lua as a box.error')
        t.assert_type(err.type, 'string', 'a core refusal carries its own type name')
        t.assert(err.type:sub(1, #TYPE_PREFIX) ~= TYPE_PREFIX,
                 ('a core type name is not one of dlm: %s'):format(err.type))
        t.assert(err.code < CODE_BASE,
                 ('a core error number sits below dlm base %d, got %s')
                 :format(CODE_BASE, err.code))
        for kind_name, kind in pairs(kind_tables()) do
            t.assert(not errors.is(err, kind),
                     ('a core %s error must not classify as %s')
                     :format(err.type, kind_name))
        end
    end
end

-- test_is_false_for_junk checks that a value that cannot carry the pair
-- classifies as no kind and is never indexed.
function g.test_is_false_for_junk()
    t.assert(not errors.is('a string', errors.IN_USE))
    t.assert(not errors.is(nil, errors.IN_USE))
    t.assert(not errors.is(42, errors.IN_USE))
    t.assert(not errors.is(true, errors.IN_USE))
    t.assert(not errors.is({}, errors.IN_USE))
end
