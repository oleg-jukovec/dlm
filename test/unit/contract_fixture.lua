--- The shapes the unit suites share: an argument refusal, a raised value
--- checked against a published kind pair, the kind a raised answer names,
--- the source walk the two auditing suites read the tree through, and the
--- shared markdown reading the two doc-pin suites read both public docs
--- through: their headings, their Contents lists and their fenced blocks.
--- It runs no box and boots nothing.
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

-- contract.md_anchor hands back the in-page anchor the markdown renderer
-- gives a heading: lowercase, every character that is not a letter, a
-- digit, a space, a hyphen or an underscore dropped, each space turned
-- into one hyphen.
function contract.md_anchor(text)
    return text:lower():gsub('[^%w %-%_]', ''):gsub(' ', '-')
end

-- contract.md_headings lists, in document order, one entry per heading
-- line that sits outside a fenced block: the line number, the level (the
-- count of leading `#`) and the heading text. A line opening with three
-- backticks toggles the fenced state, so fenced content never reads as a
-- heading.
function contract.md_headings(path)
    local found, fenced = {}, false
    for number, line in ipairs(contract.read_source(path):split('\n')) do
        if line:match('^```') ~= nil then
            fenced = not fenced
        elseif not fenced then
            local hashes, text = line:match('^(#+) +(.+)')
            if hashes ~= nil then
                found[#found + 1] = {line = number, level = #hashes, text = text}
            end
        end
    end
    return found
end

-- contract.md_fences lists, in document order, the line number of every
-- opening fence of path whose info string is info: a fence line is three
-- backticks plus the info string, so `mermaid` blocks are located without
-- reading what they hold.
function contract.md_fences(path, info)
    local found, fenced = {}, false
    for number, line in ipairs(contract.read_source(path):split('\n')) do
        local opener = line:match('^```(%S*)%s*$')
        if opener ~= nil then
            if not fenced and opener == info then
                found[#found + 1] = number
            end
            fenced = not fenced
        end
    end
    return found
end

-- contract.toc_links lists, in document order, one entry per markdown
-- list item between the file's `## Contents` heading and the next
-- heading line: the indentation in leading spaces and the link target.
-- The list is empty when the file carries no `## Contents` heading.
function contract.toc_links(path)
    local found, inside = {}, false
    for _, line in ipairs(contract.read_source(path):split('\n')) do
        if not inside then
            inside = line:match('^## Contents%s*$') ~= nil
        elseif line:match('^#') ~= nil then
            break
        else
            local spaces, target = line:match('^( *)%-%s+%[.-%]%((#[^)]*)%)')
            if spaces ~= nil then
                found[#found + 1] = {indent = #spaces, href = target}
            end
        end
    end
    return found
end

return contract
