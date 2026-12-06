--- Merge the per-process luacov stats of a test/coverage/run.sh run into
--- one luacov.stats.out for the report. The stats files arrive as
--- arguments: the shell expands the covroot glob, which keeps this file
--- free of any directory-listing dependency.
---
--- Stats names are absolute paths. The instance-side names point at the
--- renamed rock tree, which `tt rocks make` copied from these very
--- sources, so dropping the '/.rocks_cov/share/tarantool' segment maps
--- every name onto the source file: one line of one module gets one
--- counter again, no matter which process ran it.
local stats = require('luacov.stats')
local runner = require('luacov.runner')

local merged = {}
for _, path in ipairs({ ... }) do
    local data = stats.load(path)
    if data == nil then
        error(('cannot load the stats file %s'):format(path), 0)
    end
    for name, file_data in pairs(data) do
        name = name:gsub('/%.rocks_cov/share/tarantool', '', 1)
        local existing = merged[name]
        if existing == nil then
            merged[name] = file_data
        else
            -- Summing two per-file tables is luacov's own job.
            runner.update_stats(existing, file_data)
        end
    end
end

stats.save('luacov.stats.out', merged)
