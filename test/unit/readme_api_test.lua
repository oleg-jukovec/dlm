--- The README pins: the entry tables say what each published entry does,
--- the Lua module section states the lifecycle and shows the
--- acquire-refresh-release sequence with the manual init/free pair, the
--- intro names the lock-service use case and the two pictures carry the
--- service shape and the acquire decision. Reading README is pure Lua, so
--- every pin sits at the unit level.
local t = require('luatest')
local fio = require('fio')

local contract = require('test.unit.contract_fixture')
local errors = require('dlm.errors')

local g = t.group('dlm_readme_api')

local README = fio.pathjoin(contract.repo_root(), 'README.md')

-- readme_of_checkout reads README.md of this checkout with its whitespace
-- collapsed, so a needle spans lines and table cells.
local function readme_of_checkout()
    return contract.read_source(README):gsub('%s+', ' ')
end

-- occurs counts the literal occurrences of needle in text.
local function occurs(text, needle)
    local count, at = 0, 1
    while true do
        local found = text:find(needle, at, true)
        if found == nil then
            return count
        end
        count = count + 1
        at = found + #needle
    end
end

-- collect_missed hands back the needles text does not carry.
local function collect_missed(text, needles)
    local missing = {}
    for _, needle in ipairs(needles) do
        if text:find(needle, 1, true) == nil then
            missing[#missing + 1] = needle
        end
    end
    return missing
end

-- readme_lines hands back README.md as a list of lines, for the pins that
-- read where something sits rather than what it says.
local function readme_lines()
    return contract.read_source(README):split('\n')
end

-- mermaid_blocks decodes every fenced block of README.md whose info
-- string is `mermaid`, in document order. An entry carries the line its
-- opening fence sits on and the block's text with its whitespace
-- collapsed, so line wrapping inside a picture cannot break a pin, and a
-- block no closing fence ends is simply not an entry.
local function mermaid_blocks()
    local found, block = {}, nil
    for number, line in ipairs(readme_lines()) do
        if block == nil and line:match('^```mermaid%s*$') ~= nil then
            block = {from = number, lines = {}}
        elseif line:match('^```%s*$') ~= nil then
            if block ~= nil then
                found[#found + 1] = {
                    from = block.from,
                    text = table.concat(block.lines, ' '):gsub('%s+', ' '),
                }
                block = nil
            end
        elseif block ~= nil then
            block.lines[#block.lines + 1] = line
        end
    end
    return found
end

-- line_opening_with hands back the number of the first line of lines that
-- starts with text, nil when no line does.
local function line_opening_with(lines, text)
    for number, line in ipairs(lines) do
        if line:find(text, 1, true) == 1 then
            return number
        end
    end
end

-- first_non_empty hands back the first line of lines from line `from` on
-- that carries something, nil when the file ends first.
local function first_non_empty(lines, from)
    for number = from, #lines do
        if lines[number]:match('^%s*$') == nil then
            return lines[number]
        end
    end
end

-- test_both_entry_tables_carry_a_what_it_does_column checks that each of
-- the two entry tables carries exactly one What it does header cell.
function g.test_both_entry_tables_carry_a_what_it_does_column()
    t.assert_equals(occurs(readme_of_checkout(), 'What it does'), 2,
                    'both entry tables carry the column')
end

-- test_the_lua_table_says_what_each_export_does checks that the Lua entry
-- table says what each of the six exports does.
function g.test_the_lua_table_says_what_each_export_does()
    local missing = collect_missed(readme_of_checkout(), {
        'takes the named lock for `ttl` seconds, refreshes a lease',
        'deletes the lock when `token` is the one holding it',
        'creates the lock space; the DLM role calls it',
        'drops the lock space and every lease in it',
        'cut at the first live one; the DLM role installs it for GC tasks',
        'the module version',
    })
    t.assert_equals(missing, {}, 'the Lua table says what each export does')
end

-- test_the_wire_table_says_what_each_procedure_does checks that the IPROTO
-- entry table says what each stored procedure does.
function g.test_the_wire_table_says_what_each_procedure_does()
    local missing = collect_missed(readme_of_checkout(), {
        'takes the named lock for `ttl` seconds and answers the token',
        'deletes the lock when the token matches the one that holds it',
    })
    t.assert_equals(missing, {}, 'the IPROTO table says what each procedure does')
end

-- test_the_lua_module_section_states_the_lifecycle checks that the Lua
-- module section states who initializes and frees the module and how DLM
-- is removed from a cluster.
function g.test_the_lua_module_section_states_the_lifecycle()
    local missing = collect_missed(readme_of_checkout(), {
        'The DLM role owns the module\'s lifecycle',
        'calls `dlm.init()` on the read-write master as its config-apply pass',
        'ends every lease it holds and tells no holder',
        'box.schema.func.drop',
    })
    t.assert_equals(missing, {}, 'the Lua module section states the lifecycle')
end

-- test_the_lua_module_section_states_the_manual_init_cases checks that the
-- Lua module section names the only cases that call `dlm.init()` by hand.
function g.test_the_lua_module_section_states_the_manual_init_cases()
    local missing = collect_missed(readme_of_checkout(), {
        'to restore the space after a `dlm.free()`',
        'to use the Lua API on an instance that runs no role',
    })
    t.assert_equals(missing, {}, 'the Lua module section states the manual init cases')
end

-- test_the_lua_module_section_shows_the_lifecycle_example checks that the
-- Lua module example demonstrates taking, refreshing and releasing a
-- lock and the manual init/free pair. The pair and its comment are
-- counted, not just found: one occurrence each is what pins them to the
-- example.
function g.test_the_lua_module_section_shows_the_lifecycle_example()
    local readme = readme_of_checkout()
    local missing = collect_missed(readme, {
        'local taken = dlm.acquire(',
        'dlm.acquire(\'report-builder\', 60, {token = taken.token})',
        'dlm.release(\'report-builder\', taken.token)',
    })
    local comment = 'The manual case: free() drops the lock space'
    local pair = 'dlm.free() dlm.init()'
    t.assert_equals(missing, {}, 'the Lua example demonstrates the lifecycle')
    t.assert_equals(occurs(readme, comment), 1,
                    'the example names the manual case it works')
    t.assert_equals(occurs(readme, pair), 1,
                    'the example works the manual init/free pair')
end

-- test_the_intro_names_the_lock_service_use_case checks that the intro
-- puts the cluster serving lock decisions to applications that carry no
-- DLM code first, and keeps the promise of no external coordination
-- service the module has carried from the start.
function g.test_the_intro_names_the_lock_service_use_case()
    local missing = collect_missed(readme_of_checkout(), {
        'distributed lock manager for Tarantool 3',
        'your applications use that cluster',
        'any IPROTO client on any host',
        'no DLM code of its own',
        'no external coordination service is required',
    })
    t.assert_equals(missing, {}, 'the intro names the lock-service use case')
end

-- test_the_intro_states_where_lock_state_lives checks that the intro says
-- where the lock state lives, what makes it survive a failover and how a
-- caller inside the cluster reaches the same locks.
function g.test_the_intro_states_where_lock_state_lives()
    local missing = collect_missed(readme_of_checkout(), {
        'one row per name',
        'written synchronously by the elected read-write master',
        'replicated to every instance',
        'survives a failover',
        'reaches the same locks through the `dlm` Lua module',
    })
    t.assert_equals(missing, {}, 'the intro states where the lock state lives')
end

-- test_readme_holds_exactly_two_mermaid_diagrams checks that README.md
-- carries exactly two Mermaid blocks, each one ended by its own fence
-- line: a picture no closing fence ends is not a block, so the count also
-- holds the fences closed.
function g.test_readme_holds_exactly_two_mermaid_diagrams()
    t.assert_equals(#mermaid_blocks(), 2, 'README carries exactly two pictures')
end

-- test_the_service_diagram_sits_under_the_intro checks that the first
-- picture opens after the intro and before the Requirements heading, so a
-- reader sees the shape of the service before how to deploy it.
function g.test_the_service_diagram_sits_under_the_intro()
    local lines = readme_lines()
    local intro = line_opening_with(lines, 'DLM is a distributed lock manager')
    local heading = line_opening_with(lines, '## Requirements')
    local picture = mermaid_blocks()[1]
    t.assert(intro ~= nil and heading ~= nil and picture ~= nil
             and intro < picture.from and picture.from < heading,
             'the service picture sits between the intro and Requirements')
end

-- test_the_service_diagram_shows_the_service_shape checks that the first
-- picture names the callers, the role, the elected writer, the followers
-- and the replicated lock table.
function g.test_the_service_diagram_shows_the_service_shape()
    local picture = mermaid_blocks()[1]
    local missing = collect_missed(picture ~= nil and picture.text or '', {
        'dlm.acquire',
        'dlm.release',
        'roles: [roles.dlm]',
        'dlm_locks',
        'Read-write master',
        'Follower',
        'replication',
        "require('dlm')",
    })
    t.assert_equals(missing, {}, 'the service picture draws the service shape')
end

-- test_the_acquire_diagram_opens_the_lock_semantics_section checks that
-- the first line below the Lock semantics heading carrying anything opens
-- a Mermaid block, so the decision is drawn before it is listed.
function g.test_the_acquire_diagram_opens_the_lock_semantics_section()
    local lines = readme_lines()
    local heading = line_opening_with(lines, '### Lock semantics')
    local opener = heading ~= nil and first_non_empty(lines, heading + 1) or nil
    t.assert(opener ~= nil and opener:match('^```mermaid%s*$') ~= nil,
             'the acquire picture opens the Lock semantics section')
end

-- test_the_acquire_diagram_shows_the_three_verdicts checks that the second
-- picture carries the acquire signature and the three answers one attempt
-- ends in, the patience path that ends in the conflict answer included.
-- The conflict answer is read from dlm.errors: no suite restates a
-- published half.
function g.test_the_acquire_diagram_shows_the_three_verdicts()
    local picture = mermaid_blocks()[2]
    local missing = collect_missed(picture ~= nil and picture.text or '', {
        'acquire(name, ttl[, opts])',
        'granted',
        'refreshed',
        errors.IN_USE.type,
        'opts.token is the holder',
        'patience runs out',
    })
    t.assert_equals(missing, {}, 'the acquire picture draws the three verdicts')
end
