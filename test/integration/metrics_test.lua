--- Integration tests for dlm's catalog in the metrics module: the
--- documented replicaset boots with the role registering the catalog on
--- every instance, and the suite pins the ledger of one operation
--- sequence, the patience rule, the gauge following replication, and
--- the refill after the operator cleared the registry. Which entries an
--- instance carries follows its module's label capability, so the suite
--- asks each cluster directly.
local t = require('luatest')
local fio = require('fio')

local fixture = require('test.integration.cluster_fixture')
local errors = require('dlm.errors')

local g = t.group('dlm_metrics')
local gc = t.group('dlm_metrics_cleared_registry')
local gr = t.group('dlm_metrics_readme')

local ACQUIRE = 'dlm.acquire'
local RELEASE = 'dlm.release'
local CALLER = 'app_user'
local CALLER_PASSWORD = 'secret'
local TTL = 30

-- The published catalog, restated so an instance's registry can be
-- pinned against it.
local CATALOG = {
    {name = 'dlm_locks_stored', kind = 'gauge',
     help = 'Lock rows currently stored in dlm_locks on this instance'},
    {name = 'dlm_locks_granted_total', kind = 'counter',
     help = 'Locks taken by dlm.acquire on this instance'},
    {name = 'dlm_locks_refreshed_total', kind = 'counter',
     help = 'Leases refreshed by dlm.acquire on this instance'},
    {name = 'dlm_locks_released_total', kind = 'counter',
     help = 'Locks released by dlm.release on this instance'},
    {name = 'dlm_locks_expired_total', kind = 'counter',
     help = 'Expired lock rows handed to a consumer by dlm.iterate_expired '
            .. 'on this instance'},
    {name = 'dlm_errors_total', kind = 'counter', labels = {'type'},
     help = 'Errors raised by dlm on this instance, by kind'},
}

local GRANTED = 'dlm_locks_granted_total'
local REFRESHED = 'dlm_locks_refreshed_total'
local RELEASED = 'dlm_locks_released_total'
local EXPIRED = 'dlm_locks_expired_total'
local STORED = 'dlm_locks_stored'
local ERRORS = 'dlm_errors_total'
local COUNTERS = {GRANTED, REFRESHED, RELEASED, EXPIRED, ERRORS}

-- declares_labels runs inside an instance and asks its own metrics
-- module whether it reports the declared label sets the catalog's
-- labeled entry needs: the module gained them in its 1.4.0.
local DECLARES_LABELS = [[
    local major, minor = tostring(require('metrics')._VERSION or ''):match('^(%d+)%.(%d+)')
    major, minor = tonumber(major), tonumber(minor)
    return major ~= nil and minor ~= nil and (major > 1 or (major == 1 and minor >= 4))
]]

-- expected_entries is the part of the published catalog the cluster's
-- module can carry.
local function expected_entries(labels)
    local expected = {}
    for _, entry in ipairs(CATALOG) do
        if entry.labels == nil or labels then
            expected[#expected + 1] = entry
        end
    end
    return expected
end

-- read_catalog is the probe every case runs inside an instance: it lists
-- the dlm collectors the registry holds, with kind and help, and
-- collects once with the callbacks invoked so the gauge is sampled the
-- way an exporter samples it.
local READ_CATALOG = [[
    local wanted = ...
    local metrics = require('metrics')
    local state = {entries = {}, observations = {}}
    for _, collector in pairs(metrics.collectors()) do
        if wanted[collector.name] then
            state.entries[#state.entries + 1] = {
                name = collector.name, kind = collector.kind, help = collector.help,
            }
        end
    end
    for _, observation in ipairs(metrics.collect({invoke_callbacks = true})) do
        if wanted[observation.metric_name] then
            state.observations[#state.observations + 1] = {
                name = observation.metric_name, value = observation.value,
                labels = observation.label_pairs,
            }
        end
    end
    return state
]]

local WANTED = {}
for _, entry in ipairs(CATALOG) do
    WANTED[entry.name] = true
end

-- observation_key names one observation the way a test names it: the
-- catalog's one label `type` on top of the name, without the operator's
-- global labels.
local function observation_key(name, label_pairs)
    local kind = label_pairs and label_pairs.type
    if kind == nil then
        return name
    end
    return name .. '{type=' .. tostring(kind) .. '}'
end

-- catalog_state reads one instance's catalog and hands back its entries
-- by name, its observations by observation_key, and the collected
-- observations as a list.
local function catalog_state(srv)
    local state = srv:eval(READ_CATALOG, {WANTED})
    local entries, values = {}, {}
    for _, entry in ipairs(state.entries) do
        t.assert(entries[entry.name] == nil,
                 ('%s is registered twice on %s'):format(entry.name, srv.alias))
        entries[entry.name] = entry
    end
    for _, observation in ipairs(state.observations) do
        values[observation_key(observation.name, observation.labels)] = observation.value
    end
    return entries, values, state.observations
end

-- count_keys counts the entries of a map.
local function count_keys(map)
    local count = 0
    for _ in pairs(map) do
        count = count + 1
    end
    return count
end

-- carried_by answers whether a collected list holds any observation of
-- the named metric. A labeled observation is never findable by the bare
-- name in an observations-by-key map, so absence is always asserted
-- against the collected list.
local function carried_by(observations, name)
    for _, observation in ipairs(observations) do
        if observation.name == name then
            return true
        end
    end
    return false
end

-- assert_cataloged pins that the registry holds exactly the catalog
-- entries the instance's module can carry, with their kinds and help
-- strings.
local function assert_cataloged(srv, expected)
    local entries = catalog_state(srv)
    t.assert_equals(count_keys(entries), #expected,
                    ('%s: the registry holds the catalog entries'):format(srv.alias))
    for _, entry in ipairs(expected) do
        local registered = entries[entry.name]
        t.assert(registered ~= nil, ('%s: %s is registered'):format(srv.alias, entry.name))
        t.assert_equals(registered.kind, entry.kind, entry.name .. ' kind')
        t.assert_equals(registered.help, entry.help, entry.name .. ' help')
    end
end

-- delta_of answers how much one observation moved between two readings.
local function delta_of(before, after, key)
    return (after[key] or 0) - (before[key] or 0)
end

-- assert_only_moved pins that the two readings differ in exactly the
-- named observations and by exactly the named amounts.
local function assert_only_moved(before, after, moved)
    for key, amount in pairs(moved) do
        t.assert_equals(delta_of(before, after, key), amount,
                        (key .. ' must move by %s'):format(amount))
    end
    local seen = {}
    for key in pairs(before) do
        seen[key] = true
    end
    for key in pairs(after) do
        seen[key] = true
    end
    for key in pairs(seen) do
        if moved[key] == nil then
            t.assert_equals(delta_of(before, after, key), 0,
                            'an unrelated observation moved: ' .. key)
        end
    end
end

g.before_all(function()
    local cfg = fixture.add_harness_superuser(table.deepcopy(fixture.replicaset_example()))
    g.cluster = fixture.start_cluster('metrics', cfg)
    g.servers = {g.cluster['dlm-1'], g.cluster['dlm-2'], g.cluster['dlm-3']}
    g.rw = fixture.find_rw(g.servers)
    g.followers = fixture.followers_of(g.servers, g.rw)
    g.caller = fixture.connect(g.rw, CALLER, CALLER_PASSWORD)
    g.labels = g.rw:eval(DECLARES_LABELS)
    g.expected = expected_entries(g.labels)
end)

g.after_all(function()
    if g.caller ~= nil then
        pcall(g.caller.close, g.caller)
        g.caller = nil
    end
    fixture.stop_cluster(g.cluster)
    g.cluster, g.rw, g.followers = nil, nil, nil
end)

-- test_the_role_registers_the_catalog_on_every_instance checks that the
-- apply() pass registered on each instance the entries its module can
-- carry, that the gauge collects the real row count of the space, and
-- that no counter reports an observation yet: a counter materialized
-- at registration would surface here.
function g.test_the_role_registers_the_catalog_on_every_instance()
    for _, srv in ipairs(g.servers) do
        assert_cataloged(srv, g.expected)
    end
    local _, values, observations = catalog_state(g.rw)
    local rows = g.rw:eval('return #box.space.dlm_locks:select()')
    t.assert_equals(rows, 0, 'a freshly bootstrapped replicaset holds no lock')
    t.assert_equals(values[STORED], rows, 'the gauge reports the row count of dlm_locks')
    for _, name in ipairs(COUNTERS) do
        t.assert(not carried_by(observations, name),
                 ('%s carries no observation before this instance has run anything'):format(name))
    end
end

-- test_one_operation_sequence_moves_exactly_its_own_counters is the
-- ledger pin: one ordered sequence of grants, a refresh, two refusals
-- and a release moves exactly granted, refreshed, released - and the
-- matching error labels where the module carries the labeled entry.
function g.test_one_operation_sequence_moves_exactly_its_own_counters()
    local _, before = catalog_state(g.rw)
    local taken = g.caller:call(ACQUIRE, {'mt-ledger', TTL, {token = 'H'}})
    t.assert_equals(taken.token, 'H')
    g.caller:call(ACQUIRE, {'mt-ledger', TTL, {token = 'H'}})
    fixture.call_error(g.caller, ACQUIRE, {'mt-ledger', TTL, {token = 'intruder'}},
                       errors.IN_USE.type, errors.IN_USE.code)
    fixture.call_error(g.caller, RELEASE, {'mt-ledger', 'wrong'},
                       errors.STALE_TOKEN.type, errors.STALE_TOKEN.code)
    t.assert(g.caller:call(RELEASE, {'mt-ledger', 'H'}) == nil,
             'the holder releases the lock')
    local _, after = catalog_state(g.rw)

    local moved = {
        [GRANTED] = 1,
        [REFRESHED] = 1,
        [RELEASED] = 1,
    }
    if g.labels then
        moved[observation_key(ERRORS, {type = errors.IN_USE.type})] = 1
        moved[observation_key(ERRORS, {type = errors.STALE_TOKEN.type})] = 1
    end
    assert_only_moved(before, after, moved)
    if not g.labels then
        t.assert_equals(after[observation_key(ERRORS, {type = errors.IN_USE.type})], nil,
                        'a refusal raises as usual and accounts nothing without the entry')
    end
    t.assert_equals(after[EXPIRED], nil, 'no collection pass ran, so no expired observation')
end

-- test_a_wait_that_wins_bumps_the_grant_once is the patience pin: an
-- acquire that waits past the lease's expiry bumps granted exactly once
-- and the conflict counter not at all.
function g.test_a_wait_that_wins_bumps_the_grant_once()
    g.caller:call(ACQUIRE, {'mt-patience', 1, {token = 'H'}})
    local _, before = catalog_state(g.rw)

    local taken = g.caller:call(ACQUIRE, {'mt-patience', TTL, {token = 'W', timeout = 3}})
    t.assert_equals(taken.token, 'W', 'the wait wins at the expiry of the lease')

    local _, after = catalog_state(g.rw)
    assert_only_moved(before, after, {[GRANTED] = 1})
    t.assert_equals(delta_of(before, after,
                             observation_key(ERRORS, {type = errors.IN_USE.type})), 0,
                    'the attempts a caller never saw are not conflicts')
end

-- test_the_gauge_follows_replication is the follower pin: the follower's
-- gauge tracks the replicated row count while its counters carry no
-- observation, because it executed nothing itself.
function g.test_the_gauge_follows_replication()
    local follower = g.followers[1]
    g.caller:call(ACQUIRE, {'mt-replicated-1', TTL, {token = 'A'}})
    g.caller:call(ACQUIRE, {'mt-replicated-2', TTL, {token = 'B'}})

    local rows = g.rw:eval('return #box.space.dlm_locks:select()')
    fixture.wait_until(function()
        return follower:eval('return #box.space.dlm_locks:select()') == rows
    end, ('the rows to reach %s'):format(follower.alias))

    assert_cataloged(follower, g.expected)
    local _, values, observations = catalog_state(follower)
    t.assert_equals(values[STORED], rows,
                    ('the gauge follows the replicated row count, got %s vs %s')
                        :format(tostring(values[STORED]), rows))
    for _, name in ipairs(COUNTERS) do
        t.assert(not carried_by(observations, name),
                 ('a follower ran no %s, so it carries no observation'):format(name))
    end
end

-- test_a_sweep_counts_the_rows_it_hands_over is the expired pin: a pass
-- over dead and live rows hands over and counts exactly the dead ones,
-- driven through the same generator-state-control triple an expirationd
-- task consumes.
function g.test_a_sweep_counts_the_rows_it_hands_over()
    local _, before = catalog_state(g.rw)
    local handed = g.rw:eval([[
        local fiber = require('fiber')
        local now = fiber.time()
        box.space.dlm_locks:put({'mt-dead-1', 'X', now - 2, now - 30})
        box.space.dlm_locks:put({'mt-dead-2', 'Y', now - 1, now - 30})
        box.space.dlm_locks:put({'mt-live', 'Z', now + 300, now})
        local generator, state, control =
            require('dlm.core').iterate_expired({space = 'dlm_locks'})
        local seen = 0
        for _, row in generator, state, control do
            seen = seen + 1
            assert(row[3] < fiber.time())
        end
        return seen
    ]])
    t.assert_equals(handed, 2, 'the pass hands over exactly the rows below the cut')

    local _, after = catalog_state(g.rw)
    t.assert_equals(delta_of(before, after, EXPIRED), 2,
                    'each hand-over counts once')
    g.rw:eval('box.space.dlm_locks:delete{"mt-dead-1"}; ' ..
              'box.space.dlm_locks:delete{"mt-dead-2"}; ' ..
              'box.space.dlm_locks:delete{"mt-live"}')
end

gc.before_all(function()
    local cfg = fixture.add_harness_superuser(table.deepcopy(fixture.replicaset_example()))
    gc.cluster = fixture.start_cluster('metrics_cleared', cfg)
    gc.servers = {gc.cluster['dlm-1'], gc.cluster['dlm-2'], gc.cluster['dlm-3']}
    gc.rw = fixture.find_rw(gc.servers)
    gc.caller = fixture.connect(gc.rw, CALLER, CALLER_PASSWORD)
    gc.expected = expected_entries(gc.rw:eval(DECLARES_LABELS))
end)

gc.after_all(function()
    if gc.caller ~= nil then
        pcall(gc.caller.close, gc.caller)
        gc.caller = nil
    end
    fixture.stop_cluster(gc.cluster)
    gc.cluster, gc.rw = nil, nil
end)

-- test_the_catalog_returns_after_the_registry_is_cleared is the
-- self-heal pin: after metrics.clear() the next lock operation refills
-- the catalog, the new series start from that operation, and the
-- acquire's own answer is unaffected.
function gc.test_the_catalog_returns_after_the_registry_is_cleared()
    assert_cataloged(gc.rw, gc.expected)
    gc.rw:eval('require("metrics").clear()')
    local entries, values = catalog_state(gc.rw)
    t.assert_equals(next(entries), nil, 'the clear left no dlm collector')
    t.assert_equals(next(values), nil, 'and no dlm observation')

    local taken = gc.caller:call(ACQUIRE, {'mt-healed', TTL, {token = 'H'}})
    t.assert_equals(taken.token, 'H', 'the acquire answer is unaffected')

    assert_cataloged(gc.rw, gc.expected)
    local _, healed = catalog_state(gc.rw)
    t.assert_equals(healed[GRANTED], 1, 'the new series starts from the operation that refilled it')
    t.assert_equals(healed[STORED], 1, 'the gauge callback came back with the collectors')
end

-- collapsed folds the README's line wrapping away, so a pinned phrase is
-- not tied to where a line break happens to fall.
local function collapsed(text)
    return text:gsub('%s+', ' ')
end

-- test_readme_documents_the_catalog checks that README.md carries the
-- Metrics subsection with all six catalog names, the caveats an
-- operator has to know, and the Tarantool release mapping.
function gr.test_readme_documents_the_catalog()
    local readme = fixture.read_file(fio.pathjoin(fixture.repo_root, 'README.md'))
    t.assert_str_contains(readme, '### Metrics',
                          'README must carry a Metrics subsection')
    for _, entry in ipairs(CATALOG) do
        t.assert_str_contains(readme, '`' .. entry.name .. '`',
                              ('README must name %s'):format(entry.name))
    end
    local prose = collapsed(readme)
    t.assert_str_contains(prose, 'DLM never installs the module and adds no dependency for it',
                          'README must state that the module is not a DLM dependency')
    t.assert_str_contains(prose, 'per instance, never a cluster total',
                          'README must state that every series is per instance')
    t.assert_str_contains(prose, 'cannot declare labels publishes the other five metrics',
                          'README must state when the labeled entry stays inactive')
    t.assert_str_contains(prose, 'labeled counter is live by default from Tarantool 3.6',
                          'README must say which Tarantool carries the labeled entry')
end
