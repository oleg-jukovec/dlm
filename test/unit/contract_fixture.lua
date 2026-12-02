--- The shapes the unit suites share: an argument refusal, a raised value
--- checked against a published kind pair, the kind a raised answer names,
--- and the source walk the two auditing suites read the tree through. It
--- runs no box and boots nothing.
local t = require('luatest')
local fio = require('fio')

local errors = require('dlm.errors')

local contract = {}

-- The published kind tables of dlm.errors: everything the module holds
-- as a table is a kind, the two helpers are functions.
local KINDS = {}
for kind_name, kind in pairs(errors) do
    if type(kind) == 'table' then
        KINDS[kind_name] = kind
    end
end

contract.KINDS = KINDS

-- contract.assert_pair checks a raised value against a published kind,
-- both halves read from the module rather than restated.
function contract.assert_pair(err, kind)
    t.assert(err ~= nil, 'a raised answer carries an error')
    t.assert_equals(err.type, kind.type, 'the answer carries the published type')
    t.assert_equals(err.code, kind.code, 'the answer carries the published code')
end

-- contract.assert_illegal runs fn with args as its only Act and checks
-- that the answer is the DLM_ILLEGAL_PARAMS refusal.
function contract.assert_illegal(fn, ...)
    local ok, err = pcall(fn, ...)
    t.assert(not ok, 'the call must raise')
    contract.assert_pair(err, errors.ILLEGAL_PARAMS)
end

-- contract.raised_kind runs fn with args and hands back the name of the
-- published kind the answer matches, or nil when it matches none.
function contract.raised_kind(fn, ...)
    local ok, err = pcall(fn, ...)
    if ok then
        return nil
    end
    for kind_name, kind in pairs(KINDS) do
        if errors.is(err, kind) then
            return kind_name
        end
    end
    return nil
end

-- contract.repo_root locates the checkout this suite runs in, from this
-- file's path rather than from the cwd.
function contract.repo_root()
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

-- contract.lua_sources_below lists every .lua file below dir, recursively.
function contract.lua_sources_below(dir)
    local found = {}
    for _, entry in ipairs(fio.listdir(dir)) do
        local path = fio.pathjoin(dir, entry)
        if fio.path.is_dir(path) then
            for _, nested in ipairs(contract.lua_sources_below(path)) do
                found[#found + 1] = nested
            end
        elseif entry:match('%.lua$') then
            found[#found + 1] = path
        end
    end
    return found
end

-- contract.read_source reads a whole file.
function contract.read_source(path)
    local file = assert(io.open(path, 'r'))
    local content = file:read('a')
    assert(file:close())
    return content
end

return contract
