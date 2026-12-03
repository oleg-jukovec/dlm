--- The CONTRIBUTING.md pins: the Contents block follows the lead, links
--- every section heading and nests each subsection entry under its
--- section. Reading the doc is pure Lua, so every pin sits at the unit
--- level.
local t = require('luatest')
local fio = require('fio')

local contract = require('test.unit.contract_fixture')

local g = t.group('dlm_contributing_md')

local CONTRIBUTING = fio.pathjoin(contract.repo_root(), 'CONTRIBUTING.md')

-- test_the_contents_heading_follows_the_lead checks that the Contents
-- heading sits between the lead and the Toolchain heading.
function g.test_the_contents_heading_follows_the_lead()
    local lead, contents, toolchain
    for number, line in ipairs(contract.read_source(CONTRIBUTING):split('\n')) do
        if line == 'Developer-facing guide: toolchain, test gates and repository conventions.' then
            lead = number
        elseif line == '## Contents' then
            contents = number
        elseif line == '## Toolchain' then
            toolchain = number
        end
    end
    t.assert(lead ~= nil and contents ~= nil and toolchain ~= nil
             and lead < contents and contents < toolchain,
             'the Contents heading follows the lead')
end

-- test_the_contents_link_every_section_heading checks that the Contents
-- list carries, in order, one anchor per level 2 or 3 heading of the
-- doc with the Contents heading itself dropped, so no heading is
-- skipped and no entry is extra or stale.
function g.test_the_contents_link_every_section_heading()
    local expected = {}
    for _, heading in ipairs(contract.md_headings(CONTRIBUTING)) do
        if (heading.level == 2 or heading.level == 3) and heading.text ~= 'Contents' then
            expected[#expected + 1] = '#' .. contract.md_anchor(heading.text)
        end
    end
    local listed = {}
    for _, entry in ipairs(contract.toc_links(CONTRIBUTING)) do
        listed[#listed + 1] = entry.href
    end
    t.assert_equals(listed, expected, 'the Contents links every section heading')
end

-- test_the_contents_nests_subsections_under_their_section checks that a
-- Contents entry is indented exactly when its heading is level 3, so the
-- two levels of the list mirror the two levels of the doc.
function g.test_the_contents_nests_subsections_under_their_section()
    local levels = {}
    for _, heading in ipairs(contract.md_headings(CONTRIBUTING)) do
        if (heading.level == 2 or heading.level == 3) and heading.text ~= 'Contents' then
            levels[#levels + 1] = heading.level
        end
    end
    local misplaced = {}
    for number, entry in ipairs(contract.toc_links(CONTRIBUTING)) do
        local wanted = levels[number] == 3 and 2 or 0
        if entry.indent ~= wanted then
            misplaced[#misplaced + 1] = ('entry %d carries indent %d'):format(
                number, entry.indent)
        end
    end
    t.assert_equals(misplaced, {}, 'subsection entries nest under their section')
end
