--- The README.md pins: the Contents block follows the preamble and links
--- every section heading. Reading the doc is pure Lua, so every pin sits
--- at the unit level.
local t = require('luatest')
local fio = require('fio')

local contract = require('test.unit.contract_fixture')

local g = t.group('dlm_readme_md')

local README = fio.pathjoin(contract.repo_root(), 'README.md')

-- section_line hands back the line the `##` heading named text sits on,
-- nil when the file carries no such heading.
local function section_line(path, text)
    for _, heading in ipairs(contract.md_headings(path)) do
        if heading.level == 2 and heading.text == text then
            return heading.line
        end
    end
end

-- test_the_contents_heading_follows_the_preamble checks that the Contents
-- heading sits after the first Mermaid opening fence and before the
-- Requirements heading, so navigation starts below the service shape.
function g.test_the_contents_heading_follows_the_preamble()
    local contents = section_line(README, 'Contents')
    local requirements = section_line(README, 'Requirements')
    local picture = contract.md_fences(README, 'mermaid')[1]
    t.assert(contents ~= nil and requirements ~= nil and picture ~= nil
             and picture < contents and contents < requirements,
             'the Contents heading follows the preamble')
end

-- test_the_contents_link_every_section_heading checks that the Contents
-- list carries, in order, one anchor per level 2 or 3 heading of the
-- file with the Contents heading itself dropped, so no heading is
-- skipped and no entry is extra or stale.
function g.test_the_contents_link_every_section_heading()
    local expected = {}
    for _, heading in ipairs(contract.md_headings(README)) do
        if (heading.level == 2 or heading.level == 3) and heading.text ~= 'Contents' then
            expected[#expected + 1] = '#' .. contract.md_anchor(heading.text)
        end
    end
    local listed = {}
    for _, entry in ipairs(contract.toc_links(README)) do
        listed[#listed + 1] = entry.href
    end
    t.assert_equals(listed, expected, 'the Contents links every section heading')
end
