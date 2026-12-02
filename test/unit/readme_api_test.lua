--- The README module reference: the entry tables say what each published
--- entry does, and the Lua module section states the lifecycle and shows
--- the acquire-refresh-release sequence with the manual init/free pair.
--- Reading README is pure Lua, so the pin sits at the unit level.
local t = require('luatest')
local fio = require('fio')

local contract = require('test.unit.contract_fixture')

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
    local comment = 'the manual case: free() drops the lock space'
    local pair = 'dlm.free() dlm.init()'
    t.assert_equals(missing, {}, 'the Lua example demonstrates the lifecycle')
    t.assert_equals(occurs(readme, comment), 1,
                    'the example names the manual case it works')
    t.assert_equals(occurs(readme, pair), 1,
                    'the example works the manual init/free pair')
end
