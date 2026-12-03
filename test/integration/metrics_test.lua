--- The published metrics catalog on a booted replicaset: which entries an
--- instance registers, what each one observes, and how the catalog behaves
--- across a second role pass, a cleared registry and a dropped space.
--- No metrics rock is installed by the test gates: the Tarantool 3 binary
--- carries the module and its version follows the build, so this suite
--- adapts to the module the instance loads and, where that module cannot
--- declare collector labels, pins the published direction of the catalog
--- rather than the labeled series.
local t = require('luatest')
local fiber = require('fiber')
local fio = require('fio')

local fixture = require('test.integration.cluster_fixture')
local errors = require('dlm.errors')

local g = t.group('dlm_metrics')
local gc = t.group('dlm_metrics_cleared')
local gr = t.group('dlm_metrics_readme')

local ACQUIRE = 'dlm.acquire'
local RELEASE = 'dlm.release'
local TTL = 30

local CALLER = 'app_user'
local CALLER_PASSWORD = 'secret'

local STORED = 'dlm_locks_stored'
local GRANTED = 'dlm_locks_granted_total'
local REFRESHED = 'dlm_locks_refreshed_total'
local RELEASED = 'dlm_locks_released_total'
local EXPIRED = 'dlm_locks_expired_total'
local ERRORS = 'dlm_errors_total'
local LOCK_COUNTERS = {GRANTED, REFRESHED, RELEASED, EXPIRED}

-- The published catalog, read as the operator reads it: the names and the
-- kinds README's Metrics table carries, and the one entry that needs a
-- module able to declare labels.
local UNLABELED = {
    {name = STORED, kind = 'gauge'},
    {name = GRANTED, kind = 'counter'},
    {name = REFRESHED, kind = 'counter'},
    {name = RELEASED, kind = 'counter'},
    {name = EXPIRED, kind = 'counter'},
}
local LABELED = {name = ERRORS, kind = 'counter'}

-- published_entries lists the catalog an instance's own module can carry.
local function published_entries(labeled)
    local entries = {}
    for _, entry in ipairs(UNLABELED) do
        entries[#entries + 1] = entry
    end
    if labeled then
        entries[#entries + 1] = LABELED
    end
    return entries
end

-- declares_labels asks an instance what its own metrics module reports about
-- declared label sets: the module gained them in its 1.4.0.
local DECLARES_LABELS = [[
    local major, minor = tostring(require('metrics')._VERSION or ''):match('^(%d+)%.(%d+)')
    major, minor = tonumber(major), tonumber(minor)
    return major ~= nil and minor ~= nil and (major > 1 or (major == 1 and minor >= 4))
]]

-- catalog_snapshot reads one instance through the metrics module's own
-- registry: the dlm entries it holds, with the kind the registry names them
-- by, and every dlm observation the collect callbacks produce. Counters
-- only observe once something moved, so an entry can be registered and
-- absent from the observations at once.
local CATALOG_SNAPSHOT = [[
    local metrics = require('metrics')
    local state = {entries = {}, answers = {}}
    for key, collector in pairs(metrics.collectors()) do
        if collector.name ~= nil and collector.name:find('^dlm_') then
            local kind = tostring(key):sub(#collector.name + 1)
            state.entries[#state.entries + 1] = ('%s|%s'):format(collector.name,
                kind ~= '' and kind or tostring(collector.kind))
        end
    end
    table.sort(state.entries)
    for _, observation in ipairs(metrics.collect({invoke_callbacks = true})) do
        if observation.metric_name:find('^dlm_') then
            local raised_kind = (observation.label_pairs or {}).type
            state.answers[#state.answers + 1] = {
                name = observation.metric_name,
                value = tostring(observation.value),
                kind = raised_kind ~= nil and tostring(raised_kind) or nil,
            }
        end
    end
    return state
]]

-- published_text spells the catalog an instance's module can carry the way
-- the snapshot spells it.
local function published_text(labeled)
    local names = {}
    for _, entry in ipairs(published_entries(labeled)) do
        names[#names + 1] = ('%s|%s'):format(entry.name, entry.kind)
    end
    table.sort(names)
    return table.concat(names, ' ')
end

-- registered_text spells one instance's registry the same way.
local function registered_text(srv)
    return table.concat(srv:eval(CATALOG_SNAPSHOT).entries, ' ')
end

-- answer_state indexes a snapshot's observations the way a case names them:
-- a bare counter by its name, a labeled one qualified by its kind.
local function answer_state(state)
    local answers = {}
    for _, answer in ipairs(state.answers) do
        if answer.kind == nil then
            answers[answer.name] = tonumber(answer.value)
        else
            answers[('%s{type=%s}'):format(answer.name, answer.kind)] = tonumber(answer.value)
        end
    end
    return answers
end

-- error_key names the observation one published kind carries.
local function error_key(kind)
    return ('%s{type=%s}'):format(ERRORS, kind.type)
end

-- moved_keys lists how two readings differ: every observation that moved,
-- with the amount it moved by.
local function moved_keys(before, after)
    local moved, seen = {}, {}
    for key in pairs(before) do
        seen[key] = true
    end
    for key in pairs(after) do
        seen[key] = true
    end
    for key in pairs(seen) do
        local delta = (after[key] or 0) - (before[key] or 0)
        if delta ~= 0 then
            moved[key] = delta
        end
    end
    return moved
end

-- observed_lock_counters lists the lock counters a snapshot observed, which
-- is how an "accounted nothing" pin reads.
local function observed_lock_counters(state)
    local observed = {}
    for _, answer in ipairs(state.answers) do
        for _, name in ipairs(LOCK_COUNTERS) do
            if answer.name == name then
                observed[#observed + 1] = answer.name
            end
        end
    end
    return observed
end

g.before_all(function()
    g.cluster = fixture.start_cluster('metrics',
                                      fixture.add_harness_superuser(
                                          table.deepcopy(fixture.replicaset_example())))
    g.servers = {g.cluster['dlm-1'], g.cluster['dlm-2'], g.cluster['dlm-3']}
    g.rw = fixture.find_rw(g.servers)
    g.followers = fixture.followers_of(g.servers, g.rw)
    g.caller = fixture.connect(g.rw, CALLER, CALLER_PASSWORD)
    g.labeled = g.rw:eval(DECLARES_LABELS)
    g.expected = published_text(g.labeled)
end)

g.after_all(function()
    if g.caller ~= nil then
        pcall(g.caller.close, g.caller)
        g.caller = nil
    end
    fixture.stop_cluster(g.cluster)
    g.cluster, g.rw, g.followers = nil, nil, nil
end)

-- test_the_catalog_holds_the_published_entries checks that every instance
-- of the documented replicaset registers exactly the entries its own
-- metrics module can carry, each under the kind README names it by.
function g.test_the_catalog_holds_the_published_entries()
    local wrong = {}
    for _, srv in ipairs(g.servers) do
        if registered_text(srv) ~= g.expected then
            wrong[srv.alias] = registered_text(srv)
        end
    end
    t.assert_equals(wrong, {}, 'every instance registers the published catalog')
end

-- test_the_gauge_samples_an_empty_lock_table_at_boot checks that a fresh
-- replicaset reports the gauge at zero and no counter observation at all,
-- which a counter materialized at registration would surface.
function g.test_the_gauge_samples_an_empty_lock_table_at_boot()
    local state = g.rw:eval(CATALOG_SNAPSHOT)
    t.assert_equals(answer_state(state)[STORED], 0, 'the gauge samples the empty lock table')
    t.assert_equals(observed_lock_counters(state), {},
                    'no lock counter carries an observation before anything ran')
end

-- test_the_error_entry_is_registered_only_where_the_module_can_label_it
-- checks that the catalog's one conditional entry appears exactly where the
-- instance's own module declares labels.
function g.test_the_error_entry_is_registered_only_where_the_module_can_label_it()
    local holds_error_entry = registered_text(g.rw):find(('%s|%s'):format(ERRORS, LABELED.kind),
                                                        1, true) ~= nil
    t.assert_equals(holds_error_entry, g.labeled,
                    'the labeled entry is registered exactly where the module declares labels')
end

-- test_a_second_role_pass_leaves_the_registered_catalog checks that
-- registering again neither restarts the series an instance already carries
-- nor replaces the registry.
function g.test_a_second_role_pass_leaves_the_registered_catalog()
    g.caller:call(ACQUIRE, {'mt-second-pass', TTL, {token = 'H'}})
    local before = answer_state(g.rw:eval(CATALOG_SNAPSHOT))
    local entries_before = registered_text(g.rw)
    g.rw:eval('require("roles.dlm").apply()')
    local after_state = g.rw:eval(CATALOG_SNAPSHOT)

    t.assert_equals(registered_text(g.rw), entries_before,
                    'a second pass leaves the registry holding the same entries')
    t.assert_equals(answer_state(after_state)[GRANTED], before[GRANTED],
                    'a second pass does not restart the counters')
    g.caller:call(RELEASE, {'mt-second-pass', 'H'})
end

-- test_one_operation_sequence_moves_exactly_its_own_counters checks that
-- one ordered sequence of a grant, a refresh, two refusals and a release
-- moves exactly the counters of the outcomes it produced.
function g.test_one_operation_sequence_moves_exactly_its_own_counters()
    local before = answer_state(g.rw:eval(CATALOG_SNAPSHOT))
    g.caller:call(ACQUIRE, {'mt-ledger', TTL, {token = 'H'}})
    g.caller:call(ACQUIRE, {'mt-ledger', TTL, {token = 'H'}})
    fixture.call_error(g.caller, ACQUIRE, {'mt-ledger', TTL, {token = 'intruder'}},
                       errors.IN_USE.type, errors.IN_USE.code)
    fixture.call_error(g.caller, RELEASE, {'mt-ledger', 'wrong'},
                       errors.STALE_TOKEN.type, errors.STALE_TOKEN.code)
    g.caller:call(RELEASE, {'mt-ledger', 'H'})
    local after = answer_state(g.rw:eval(CATALOG_SNAPSHOT))

    local wanted = {[GRANTED] = 1, [REFRESHED] = 1, [RELEASED] = 1}
    if g.labeled then
        wanted[error_key(errors.IN_USE)] = 1
        wanted[error_key(errors.STALE_TOKEN)] = 1
    end
    t.assert_equals(moved_keys(before, after), wanted,
                    'only the counters of the outcomes this sequence produced moved')
end

-- test_a_refusal_accounts_nothing_without_the_labeled_entry checks that an
-- instance whose module cannot carry the labeled entry still refuses as
-- published and accounts no error.
function g.test_a_refusal_accounts_nothing_without_the_labeled_entry()
    fixture.call_error(g.caller, RELEASE, {'mt-unlabeled', 'T'},
                       errors.NOT_FOUND.type, errors.NOT_FOUND.code)
    local after = answer_state(g.rw:eval(CATALOG_SNAPSHOT))
    t.skip_if(g.labeled, 'this build carries a module able to label the error entry')
    t.assert_equals(after[ERRORS], nil, 'no error observation exists behind a refusal')
end

-- raise_published_refusals is the Act of one case: it drives a CALLer of a
-- live lock table through one refusal of every published kind such a CALL can
-- raise against a live space and hands back the kinds it raised. The two kinds
-- missing from the list need the space gone or a follower, and each has its own
-- case below.
local function raise_published_refusals(cn, name)
    local raised = {}
    for _, refusal in ipairs({
        {kind = errors.IN_USE, entry = ACQUIRE, args = {name, TTL, {token = 'intruder'}}},
        {kind = errors.STALE_TOKEN, entry = RELEASE, args = {name, 'wrong'}},
        {kind = errors.NOT_FOUND, entry = RELEASE, args = {('%s-absent'):format(name), 'T'}},
        {kind = errors.ILLEGAL_PARAMS, entry = ACQUIRE, args = {name, 0}},
    }) do
        fixture.call_error(cn, refusal.entry, refusal.args, refusal.kind.type, refusal.kind.code)
        raised[#raised + 1] = refusal.kind
    end
    return raised
end

-- test_a_labeled_module_accounts_each_raised_kind checks that on a build
-- whose module declares labels each raised kind lands once under its own
-- label.
function g.test_a_labeled_module_accounts_each_raised_kind()
    t.skip_if(not g.labeled, 'this build carries a module predating declared labels')
    local before = answer_state(g.rw:eval(CATALOG_SNAPSHOT))
    g.caller:call(ACQUIRE, {'mt-kinds', TTL, {token = 'H'}})
    local raised = raise_published_refusals(g.caller, 'mt-kinds')
    g.caller:call(RELEASE, {'mt-kinds', 'H'})

    local wanted = {[GRANTED] = 1, [RELEASED] = 1}
    for _, kind in ipairs(raised) do
        wanted[error_key(kind)] = 1
    end
    t.assert_equals(moved_keys(before, answer_state(g.rw:eval(CATALOG_SNAPSHOT))), wanted,
                    'each raised kind is accounted once under its own label')
end

-- test_a_missing_space_is_accounted_under_its_own_kind checks that the kind an
-- operator's own gap raises lands under its own label: the CALL says what is
-- missing and the ledger moves by that kind alone.
function g.test_a_missing_space_is_accounted_under_its_own_kind()
    t.skip_if(not g.labeled, 'this build carries a module predating declared labels')
    local before = answer_state(g.rw:eval(CATALOG_SNAPSHOT))
    g.rw:eval('require("dlm").free()')
    local verdict = fixture.acquire_verdict(g.caller, 'mt-no-space', TTL)
    g.rw:eval('require("dlm").init()')

    t.assert_equals(verdict, errors.NOT_INITIALIZED.type, 'the CALL says what is missing')
    t.assert_equals(moved_keys(before, answer_state(g.rw:eval(CATALOG_SNAPSHOT))),
                    {[error_key(errors.NOT_INITIALIZED)] = 1},
                    'the gap is accounted under its own kind and nothing else')
end

-- test_a_follower_accounts_its_read_only_refusal_under_its_own_kind checks
-- that a refusal raised in the instance itself rather than through a CALL is
-- accounted on the instance that raised it.
function g.test_a_follower_accounts_its_read_only_refusal_under_its_own_kind()
    t.skip_if(not g.labeled, 'this build carries a module predating declared labels')
    local follower = g.followers[1]
    local before = answer_state(follower:eval(CATALOG_SNAPSHOT))
    local raised = follower:eval([[
        local ok, err = pcall(require('dlm').init)
        return not ok and err.type or 'answered'
    ]])

    t.assert_equals(raised, errors.READ_ONLY.type, 'the follower refuses the management entry')
    t.assert_equals(moved_keys(before, answer_state(follower:eval(CATALOG_SNAPSHOT))),
                    {[error_key(errors.READ_ONLY)] = 1},
                    'the refusal is accounted on the instance that raised it')
end

-- test_a_wait_that_wins_bumps_the_grant_once checks that the attempts a
-- caller never saw are not accounted as conflicts.
function g.test_a_wait_that_wins_bumps_the_grant_once()
    g.caller:call(ACQUIRE, {'mt-patience', 1, {token = 'H'}})
    local before = answer_state(g.rw:eval(CATALOG_SNAPSHOT))
    g.caller:call(ACQUIRE, {'mt-patience', TTL, {token = 'W', timeout = 3}})
    local after = answer_state(g.rw:eval(CATALOG_SNAPSHOT))

    t.assert_equals(moved_keys(before, after), {[GRANTED] = 1},
                    'a waited win is one grant and no conflict')
    g.caller:call(RELEASE, {'mt-patience', 'W'})
end

-- test_the_gauge_follows_replication checks that a follower exports the
-- lock count replication gave it while its own counters stay empty.
function g.test_the_gauge_follows_replication()
    local follower = g.followers[1]
    g.caller:call(ACQUIRE, {'mt-replicated-1', TTL, {token = 'A'}})
    g.caller:call(ACQUIRE, {'mt-replicated-2', TTL, {token = 'B'}})
    fixture.wait_until(function()
        return fixture.gauge_value(follower, STORED) == 2
    end, ('the lock count to reach %s'):format(follower.alias))

    local state = follower:eval(CATALOG_SNAPSHOT)
    t.assert_equals(answer_state(state)[STORED], 2,
                    'the follower exports the replicated lock count')
    t.assert_equals(observed_lock_counters(state), {},
                    'the follower accounted nothing, it ran no operation itself')
    g.caller:call(RELEASE, {'mt-replicated-1', 'A'})
    g.caller:call(RELEASE, {'mt-replicated-2', 'B'})
end

-- test_the_gauge_reads_zero_with_the_space_gone checks that the window an
-- operator opens with dlm.free() reads as nothing stored instead of
-- breaking the collection.
function g.test_the_gauge_reads_zero_with_the_space_gone()
    g.caller:call(ACQUIRE, {'mt-freed', TTL, {token = 'H'}})
    g.rw:eval('require("dlm").free()')
    local state = g.rw:eval(CATALOG_SNAPSHOT)

    t.assert_equals(answer_state(state)[STORED], 0, 'an absent space reads as nothing stored')
    g.rw:eval('require("dlm").init()')
    t.assert_equals(fixture.acquire_verdict(g.caller, 'mt-freed', TTL, {token = 'H'}), 'H',
                    'the surface answers again once the space is back')
    g.caller:call(RELEASE, {'mt-freed', 'H'})
end

-- handed_over runs one pass of the published cutter inside the instance and
-- hands back how many rows it gave up, which is exactly what a consumer such
-- as a GC task sees.
local handed_over = [[
    local generator, state, control = require('dlm').iterate_expired('dlm_locks')
    local seen = 0
    for _ in generator, state, control do
        seen = seen + 1
    end
    return seen
]]

-- test_a_pass_hands_over_only_the_dead_rows checks that the one counter no
-- lock operation moves counts hand-overs: with two dead leases and one live
-- lease stored the cutter hands over the dead pair, and each hand-over is
-- accounted once.
function g.test_a_pass_hands_over_only_the_dead_rows()
    g.caller:call(ACQUIRE, {'mt-dead-1', 1, {token = 'D1'}})
    g.caller:call(ACQUIRE, {'mt-dead-2', 1, {token = 'D2'}})
    g.caller:call(ACQUIRE, {'mt-live', TTL, {token = 'L'}})
    local before = answer_state(g.rw:eval(CATALOG_SNAPSHOT))
    fiber.sleep(1.5)
    local seen = g.rw:eval(handed_over)

    t.assert_equals(seen, 2, 'the pass stops at the first lease still alive')
    t.assert_equals(moved_keys(before, answer_state(g.rw:eval(CATALOG_SNAPSHOT))), {[EXPIRED] = 2},
                    'each hand-over is accounted once and nothing else moves')
    g.caller:call(RELEASE, {'mt-live', 'L'})
end

gc.before_all(function()
    gc.cluster = fixture.start_cluster('metrics_cleared',
                                       fixture.add_harness_superuser(
                                           table.deepcopy(fixture.replicaset_example())))
    gc.servers = {gc.cluster['dlm-1'], gc.cluster['dlm-2'], gc.cluster['dlm-3']}
    gc.rw = fixture.find_rw(gc.servers)
    gc.caller = fixture.connect(gc.rw, CALLER, CALLER_PASSWORD)
end)

gc.after_all(function()
    if gc.caller ~= nil then
        pcall(gc.caller.close, gc.caller)
        gc.caller = nil
    end
    fixture.stop_cluster(gc.cluster)
    gc.cluster, gc.rw = nil, nil
end)

-- test_the_catalog_returns_after_the_registry_is_cleared checks that after
-- the operator clears the registry the next lock operation refills the
-- catalog and its series start from that operation.
function gc.test_the_catalog_returns_after_the_registry_is_cleared()
    gc.rw:eval('require("metrics").clear()')
    t.assert_equals(registered_text(gc.rw), '', 'the clear left no dlm entry')

    gc.caller:call(ACQUIRE, {'mt-healed', TTL, {token = 'H'}})
    local healed = answer_state(gc.rw:eval(CATALOG_SNAPSHOT))
    t.assert_equals(healed[GRANTED], 1, 'the new series start from the operation that refilled them')
    t.assert_equals(healed[STORED], 1, 'the gauge callback came back with the collectors')
    gc.caller:call(RELEASE, {'mt-healed', 'H'})
end

-- test_readme_documents_the_catalog checks that README.md carries the
-- Metrics subsection with all six catalog names and the caveats an operator
-- has to know.
function gr.test_readme_documents_the_catalog()
    local readme = fixture.read_file(fio.pathjoin(fixture.repo_root, 'README.md')):gsub('%s+', ' ')
    local missing = {}
    for _, needle in ipairs({'### Metrics', 'DLM never installs the module and adds no dependency',
                            'per instance, never a cluster total',
                            'cannot declare labels publishes the other five metrics',
                            'labeled counter is live by default from Tarantool 3.6',
                            '`' .. STORED .. '`', '`' .. GRANTED .. '`', '`' .. REFRESHED .. '`',
                            '`' .. RELEASED .. '`', '`' .. EXPIRED .. '`', '`' .. ERRORS .. '`'}) do
        if readme:find(needle, 1, true) == nil then
            missing[#missing + 1] = needle
        end
    end
    t.assert_equals(missing, {}, 'README names the catalog and the caveats it carries')
end
