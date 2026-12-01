--- Unit tests for dlm/metrics.lua: the catalog it registers, the
--- accounting hooks, the gauge sample, and the degraded states where
--- the metrics module is absent, broken, or too old to carry the
--- labeled entry.
---
--- Pure Lua, no box.cfg. A metrics module once loaded stays loaded for
--- the process, so each setup that swaps what the loader supplies runs
--- in its own group. The installed module's label capability follows
--- the build, so what an assertion expects follows what that module
--- declares, and the labeled-module group pins the labeled accounting
--- regardless of the build's own module.
local t = require('luatest')
local fiber = require('fiber')

local g = t.group('dlm_metrics_unit')
local ga = t.group('dlm_metrics_absent_module')
local gb = t.group('dlm_metrics_refusing_registry')
local go = t.group('dlm_metrics_bumping_registry')
local gd = t.group('dlm_metrics_unlabeled_module')
local gu = t.group('dlm_metrics_unparsable_version')
local gv = t.group('dlm_metrics_refusing_version')
local gl = t.group('dlm_metrics_labeled_module')

-- The published catalog, restated so the registry can be pinned
-- against it: names, kinds, help strings and labels.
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

local DLM_MODULES = {'dlm', 'dlm.core', 'dlm.errors', 'dlm.metrics'}

-- dlm_kinds lists the kinds of one dlm.errors instance as {name, kind}
-- pairs.
local function dlm_kinds(errors)
    local kinds = {}
    for kind_name, kind in pairs(errors) do
        if type(kind) == 'table' then
            kinds[#kinds + 1] = {name = kind_name, kind = kind}
        end
    end
    return kinds
end

-- swap_dlm unloads the dlm modules so that the next require binds them
-- to the metrics module the loader supplies, and hands back a restorer
-- that puts the instances the other suites keep using back in place.
local function swap_dlm()
    local saved = {}
    for _, name in ipairs(DLM_MODULES) do
        saved[name] = package.loaded[name]
        package.loaded[name] = nil
    end
    return function()
        for _, name in ipairs(DLM_MODULES) do
            package.loaded[name] = saved[name]
        end
    end
end

local EXPIRES_AT = 3

-- lock_space_stub puts a fake dlm_locks and the fake transaction
-- primitives the service drives under box, and hands back the committed
-- rows with a restorer. Only the plain path is here: what this stub has
-- to show is that the accounting points leave the decisions alone.
local function lock_space_stub(rows, expiry_rows)
    local fixture = {rows = rows or {}}

    local space = {index = {expires_at_idx = {}}}
    function space.get(_, key)
        return fixture.rows[key[1]]
    end
    function space.put(_, row)
        assert(fixture.open, 'a write must sit inside a transaction')
        fixture.staged = {op = 'put', row = row}
        return row
    end
    function space.delete(_, key)
        assert(fixture.open, 'a write must sit inside a transaction')
        fixture.staged = {op = 'delete', name = key[1]}
    end
    function space.index.expires_at_idx.pairs()
        local sorted = {}
        for _, row in ipairs(expiry_rows or {}) do
            sorted[#sorted + 1] = row
        end
        table.sort(sorted, function(a, b) return a[EXPIRES_AT] < b[EXPIRES_AT] end)
        return {
            take_while = function(_, verdict)
                local kept = {}
                for _, row in ipairs(sorted) do
                    if not verdict(row) then
                        break
                    end
                    kept[#kept + 1] = row
                end
                local cursor = 0
                return function()
                    cursor = cursor + 1
                    if kept[cursor] == nil then
                        return nil
                    end
                    return kept, kept[cursor]
                end
            end,
        }
    end

    local primitives = {
        space = {dlm_locks = space},
        begin = function()
            fixture.open = true
            fixture.staged = nil
        end,
        commit = function()
            fixture.open = false
            if fixture.staged == nil then
                return
            end
            if fixture.staged.op == 'put' then
                fixture.rows[fixture.staged.row[1]] = fixture.staged.row
            else
                fixture.rows[fixture.staged.name] = nil
            end
            fixture.staged = nil
        end,
        rollback = function()
            fixture.open = false
            fixture.staged = nil
        end,
    }
    local replaced = {}
    for field, primitive in pairs(primitives) do
        replaced[field] = rawget(box, field)
        box[field] = primitive
    end
    fixture.restore = function()
        for field in pairs(primitives) do
            box[field] = replaced[field]
        end
    end
    return fixture
end

-- assert_lock_answers runs the whole lock surface against the fake
-- space and pins every verdict. Every degraded setup runs it: what the
-- metrics integration may not do is change any of them.
local function assert_lock_answers(core, errors)
    local fixture = lock_space_stub({}, {{'dead', 'D', fiber.time() - 1, 0}})

    local taken = core.acquire('k', 30, {token = 'T'})
    t.assert_equals(taken, {token = 'T'}, 'an absent name is granted')
    local refreshed = core.acquire('k', 45, {token = 'T'})
    t.assert_equals(refreshed, {token = 'T'}, 'the holding token refreshes in place')

    local ok, err = pcall(core.acquire, 'k', 30, {token = 'foreign'})
    t.assert(not ok, 'a foreign token on a held lock must raise')
    t.assert(errors.is(err, errors.IN_USE), 'and it must be IN_USE')

    ok, err = pcall(core.release, 'k', 'foreign')
    t.assert(not ok and errors.is(err, errors.STALE_TOKEN),
             'a foreign token must answer STALE_TOKEN')
    ok, err = pcall(core.release, 'absent', 'T')
    t.assert(not ok and errors.is(err, errors.NOT_FOUND),
             'an absent name must answer NOT_FOUND')

    fixture.rows.held = {'held', 'H', fiber.time() + 0.05, fiber.time()}
    local started = fiber.time()
    taken = core.acquire('held', 30, {token = 'W', timeout = 2})
    t.assert_equals(taken, {token = 'W'}, 'the wait takes the lock at its expiry')
    t.assert(fiber.time() - started >= 0.04, 'and the wait really waited')

    t.assert(core.release('k', 'T') == nil, 'the holder releases its lock')
    t.assert(fixture.rows.k == nil, 'and the row is gone')

    local handed = {}
    for _, tuple in core.iterate_expired({space = 'dlm_locks'}) do
        handed[#handed + 1] = tuple[1]
    end
    t.assert_equals(handed, {'dead'}, 'the pass hands out the dead prefix only')

    fixture.restore()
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

-- count_keys counts the entries of a map.
local function count_keys(map)
    local count = 0
    for _ in pairs(map) do
        count = count + 1
    end
    return count
end

-- fake_module stands in for the metrics module where the loader has to
-- supply one: it records registrations and bumps - a bump as an
-- observation keyed by observation_key, so a test sees the label pairs
-- a hook passed - and its reported version decides whether dlm
-- registers the labeled entry, exactly as for the real module.
local function fake_module()
    local fake = {broken_where = nil, _VERSION = '1.6.1',
                  registered = {}, callbacks = {}, bumps = {}}

    local function create(kind, name, help, labels)
        if fake.broken_where == 'create' then
            error('the registry refuses to create a collector')
        end
        local collector = {name = name, kind = kind, help = help, labels = labels}
        function collector.inc(_, delta, label_pairs)
            if fake.broken_where == 'inc' then
                error('the collector refuses a bump')
            end
            local key = observation_key(name, label_pairs)
            fake.bumps[key] = (fake.bumps[key] or 0) + delta
        end
        function collector.set(_, value)
            fake.bumps[name] = value
        end
        fake.registered[name] = collector
        return collector
    end

    fake.counter = function(name, help, _, labels)
        return create('counter', name, help, labels)
    end
    fake.gauge = function(name, help, _, labels)
        return create('gauge', name, help, labels)
    end
    fake.collectors = function()
        return fake.registered
    end
    fake.register_callback = function(callback)
        fake.callbacks[callback] = true
    end
    return fake
end

-- The group uses the metrics module the build actually ships, and
-- skips where it cannot be loaded.
local m
local metrics
local labels_supported

-- declares_labels answers whether a module reports the declared label
-- sets the catalog's labeled entry needs: the module gained them in
-- its 1.4.0.
local function declares_labels(module)
    local major, minor = tostring(module._VERSION or ''):match('^(%d+)%.(%d+)')
    major, minor = tonumber(major), tonumber(minor)
    return major ~= nil and minor ~= nil and (major > 1 or (major == 1 and minor >= 4))
end

g.before_all(function()
    local ok, loaded = pcall(require, 'metrics')
    m = ok and loaded or nil
    if m ~= nil then
        metrics = require('dlm.metrics')
        m.clear()
        labels_supported = declares_labels(m)
    end
end)

g.after_all(function()
    if m ~= nil then
        m.clear()
    end
end)

-- observations collects with the callbacks invoked and hands back every
-- dlm observation, keyed by observation_key.
local function observations()
    local found = {}
    for _, observation in ipairs(m.collect({invoke_callbacks = true})) do
        if observation.metric_name:match('^dlm_') then
            found[observation_key(observation.metric_name, observation.label_pairs)]
                = observation.value
        end
    end
    return found
end

-- registered_entries reads the dlm-named collectors out of the
-- registry, extras and duplicates included.
local function registered_entries()
    local found = {}
    for _, collector in pairs(m.collectors()) do
        if collector.name:match('^dlm_') then
            found[#found + 1] = {
                name = collector.name,
                kind = collector.kind,
                help = collector.help,
                labels = collector.label_keys,
                collector = collector,
            }
        end
    end
    return found
end

-- expected_catalog is the part of the published catalog this process's
-- module can carry.
local function expected_catalog()
    local expected = {}
    for _, entry in ipairs(CATALOG) do
        if entry.labels == nil or labels_supported then
            expected[#expected + 1] = entry
        end
    end
    return expected
end

-- assert_catalog pins that the registry holds exactly the entries the
-- module can carry, with their kind, help and labels.
local function assert_catalog(what)
    local entries = registered_entries()
    local expected = expected_catalog()
    t.assert_equals(#entries, #expected, what .. ': the registry holds the catalog entries')
    local by_name = {}
    for _, entry in ipairs(entries) do
        t.assert(by_name[entry.name] == nil,
                 ('%s: %s is registered twice'):format(what, entry.name))
        by_name[entry.name] = entry
    end
    for _, expected_entry in ipairs(expected) do
        local entry = assert(by_name[expected_entry.name],
                             ('%s: %s is missing'):format(what, expected_entry.name))
        t.assert_equals(entry.kind, expected_entry.kind, expected_entry.name .. ' kind')
        t.assert_equals(entry.help, expected_entry.help, expected_entry.name .. ' help')
        t.assert_equals(entry.labels, expected_entry.labels,
                        expected_entry.name .. ' labels')
    end
end

-- space_stub puts a fake box.space under box holding a dlm_locks that
-- answers the given row count - or no space at all when rows is nil -
-- and hands back a restorer.
local function space_stub(rows)
    local space = nil
    if rows ~= nil then
        space = {count = function() return rows end}
    end
    local replaced = rawget(box, 'space')
    rawset(box, 'space', {dlm_locks = space})
    return function()
        rawset(box, 'space', replaced)
    end
end

-- test_requiring_dlm_registers_nothing checks that loading the dlm
-- surface adds no collector and no callback: the catalog comes from a
-- registration, never from a require.
function g.test_requiring_dlm_registers_nothing()
    if m == nil then
        t.skip('the metrics module is not installed')
    end
    local before = #registered_entries()
    local callbacks = m.registry.callbacks

    local restore = swap_dlm()
    local fresh_metrics = require('dlm.metrics')
    require('dlm.core')
    require('dlm.errors')
    require('dlm')
    restore()

    t.assert_not_equals(fresh_metrics, metrics, 'a genuinely fresh module load')
    t.assert_equals(#registered_entries(), before, 'requiring dlm registers no collector')
    t.assert(m.registry.callbacks == callbacks, 'requiring dlm registers no callback')
end

-- test_registration_creates_the_catalog_once checks that one
-- registration pass puts exactly the entries the module can carry in
-- the registry, the labeled one exactly when the module can declare
-- labels, and that further passes change nothing.
function g.test_registration_creates_the_catalog_once()
    if m == nil then
        t.skip('the metrics module is not installed')
    end
    t.assert(metrics.register(), 'the module is installed, so the catalog is live')
    assert_catalog('one pass')
    local labeled_present = false
    for _, entry in ipairs(registered_entries()) do
        if entry.name == 'dlm_errors_total' then
            labeled_present = true
        end
    end
    t.assert_equals(labeled_present, labels_supported,
                    'the labeled entry is registered exactly when the module can carry it')
    local first = {}
    for _, entry in ipairs(registered_entries()) do
        first[entry.name] = entry.collector
    end

    t.assert(metrics.register(), 'a second pass keeps the catalog live')
    t.assert(metrics.register(), 'and a third does too')
    assert_catalog('three passes')
    for _, entry in ipairs(registered_entries()) do
        t.assert(first[entry.name] == entry.collector,
                 ('%s: a further pass must not replace the collector'):format(entry.name))
    end
end

-- test_each_hook_bumps_only_its_own_counter checks the ledger: each
-- hook moves its own observation by its argument, and nothing else
-- moves.
function g.test_each_hook_bumps_only_its_own_counter()
    if m == nil then
        t.skip('the metrics module is not installed')
    end
    m.clear()
    metrics.register()

    local function assert_bump(key, delta, action)
        local before = observations()
        action()
        local after = observations()
        if delta == 0 then
            t.assert_equals(after[key], before[key], key .. ' must gain no observation')
        else
            t.assert_equals(after[key], (before[key] or 0) + delta,
                            (key .. ' must move by %s'):format(delta))
        end
        for name, value in pairs(after) do
            if name ~= key then
                t.assert_equals(value, before[name], 'another observation moved: ' .. name)
            end
        end
        for name, value in pairs(before) do
            if name ~= key then
                t.assert_equals(after[name], value, 'another observation moved: ' .. name)
            end
        end
    end

    assert_bump('dlm_locks_granted_total', 1, metrics.granted)
    assert_bump('dlm_locks_refreshed_total', 1, metrics.refreshed)
    assert_bump('dlm_locks_released_total', 1, metrics.released)
    assert_bump('dlm_locks_expired_total', 0, function()
        metrics.expired(0)
    end)
    t.assert_equals(observations()['dlm_locks_expired_total'], nil,
                    'a hand-over of nothing creates no observation')
    assert_bump('dlm_locks_expired_total', 3, function()
        metrics.expired(3)
    end)
end

-- test_error_accounting_labels_the_raised_kind checks that every
-- raised kind bumps exactly the observation labeled by that kind,
-- leaving the raised object untouched, and that on a module which
-- cannot declare labels a raise creates no observation at all.
function g.test_error_accounting_labels_the_raised_kind()
    if m == nil then
        t.skip('the metrics module is not installed')
    end
    local errors = require('dlm.errors')
    local core = require('dlm.core')
    m.clear()
    metrics.register()

    local kinds = dlm_kinds(errors)
    t.assert_equals(#kinds, 6, 'dlm raises six kinds')

    for _, entry in ipairs(kinds) do
        local raised, err = pcall(errors.new, entry.kind, 'accounted ' .. entry.name)
        t.assert(not raised, 'errors.new must raise')
        t.assert_equals(err.type, entry.kind.type, 'the raised object keeps its type')
        t.assert_equals(err.code, entry.kind.code, 'the raised object keeps its code')
        local key = observation_key('dlm_errors_total', {type = entry.kind.type})
        if labels_supported then
            t.assert_equals(observations()[key], 1,
                            (entry.name .. ' must be counted once under its own label'))
        else
            t.assert_equals(observations()[key], nil,
                            (entry.name .. ' must create no observation on an old module'))
        end
    end
    t.assert_equals(observations()['dlm_locks_granted_total'], nil,
                    'an error bumps no lock counter')

    local before = observations()
    local accepted = pcall(core.acquire, 'k', 0)
    t.assert(not accepted, 'a ttl below the floor is refused')
    local illegal = observation_key('dlm_errors_total',
                                    {type = errors.ILLEGAL_PARAMS.type})
    if labels_supported then
        t.assert_equals(observations()[illegal], (before[illegal] or 0) + 1,
                        'a refusal raised through acquire is accounted at its raise site')
    else
        t.assert_equals(observations()[illegal], nil,
                        'a refusal raises as before and accounts nothing on an old module')
    end
end

-- test_the_gauge_samples_this_instance checks that the gauge reads the
-- space's row count at collection time and that a missing space reads
-- as zero.
function g.test_the_gauge_samples_this_instance()
    if m == nil then
        t.skip('the metrics module is not installed')
    end
    m.clear()
    metrics.register()

    t.assert_equals(observations()['dlm_locks_stored'], nil,
                    'with box unconfigured the gauge stays unsampled')

    local restore = space_stub(4)
    t.assert_equals(observations()['dlm_locks_stored'], 4, 'the gauge reads the row count')
    restore()

    restore = space_stub(nil)
    t.assert_equals(observations()['dlm_locks_stored'], 0, 'a missing space reads as zero')
    restore()
end

-- test_the_catalog_refills_after_a_clear checks that the registration
-- call brings the catalog and the gauge callback back and that later
-- bumps land in the new observations.
function g.test_the_catalog_refills_after_a_clear()
    if m == nil then
        t.skip('the metrics module is not installed')
    end
    m.clear()
    metrics.register()
    metrics.granted()
    metrics.granted()
    t.assert_equals(observations()['dlm_locks_granted_total'], 2, 'the catalog is live')

    m.clear()
    t.assert_equals(#registered_entries(), 0, 'the operator cleared the registry')
    t.assert(metrics.register(), 'and the registration call re-asserts it')
    assert_catalog('after a clear')

    metrics.granted()
    t.assert_equals(observations()['dlm_locks_granted_total'], 1,
                    'a bump lands in the new observation')
    local restore = space_stub(1)
    t.assert_equals(observations()['dlm_locks_stored'], 1, 'the gauge callback came back too')
    restore()
end

-- A group where the loader refuses the metrics module: the whole dlm
-- surface must run as if the integration did not exist.
local absent_core
local absent_errors
local absent_metrics
local restore_absent_dlm
local restore_absent_metrics
local refusals

ga.before_all(function()
    refusals = 0
    -- The target binary has a built-in metrics module to find, so the
    -- refusal has to be a loader that answers the lookup and then raises.
    table.insert(package.loaders, 1, function(name)
        if name ~= 'metrics' then
            return nil
        end
        refusals = refusals + 1
        return function()
            error('the test loader refuses the metrics module', 0)
        end
    end)
    restore_absent_metrics = package.loaded['metrics']
    package.loaded['metrics'] = nil
    restore_absent_dlm = swap_dlm()
    absent_core = require('dlm.core')
    absent_errors = require('dlm.errors')
    absent_metrics = require('dlm.metrics')
end)

ga.after_all(function()
    restore_absent_dlm()
    package.loaded['metrics'] = restore_absent_metrics
    table.remove(package.loaders, 1)
end)

-- test_a_missing_module_is_looked_up_once checks that the service asks
-- the loader for the metrics module at most once per process, however
-- many accounting points run.
function ga.test_a_missing_module_is_looked_up_once()
    t.assert_equals(refusals, 0, 'requiring dlm does not look the module up')
    t.assert_equals(absent_metrics.register(), false, 'the catalog is not live')
    absent_metrics.granted()
    absent_metrics.refreshed()
    absent_metrics.released()
    absent_metrics.expired(2)
    local raised = pcall(absent_errors.new, absent_errors.IN_USE, 'no metrics here')
    t.assert(not raised, 'the kind still raises')

    t.assert_equals(refusals, 1, 'one module search per process, not one per hook')
    t.assert_equals(absent_metrics.register(), false, 'and the answer stays no')
    t.assert_equals(refusals, 1, 'with no second search')
end

-- test_a_missing_module_leaves_the_lock_surface_alone checks that the
-- lock surface answers identically when the module is refused.
function ga.test_a_missing_module_leaves_the_lock_surface_alone()
    assert_lock_answers(absent_core, absent_errors)
end

-- Two groups where the module loads but its registry is broken, one per
-- failure mode.
local broken
local broken_core
local broken_errors
local broken_metrics
local restore_broken_dlm
local restore_broken_metrics

gb.before_all(function()
    broken = fake_module()
    broken.broken_where = 'create'
    restore_broken_metrics = package.loaded['metrics']
    package.loaded['metrics'] = broken
    restore_broken_dlm = swap_dlm()
    broken_core = require('dlm.core')
    broken_errors = require('dlm.errors')
    broken_metrics = require('dlm.metrics')
end)

gb.after_all(function()
    restore_broken_dlm()
    package.loaded['metrics'] = restore_broken_metrics
end)

-- test_a_registry_that_refuses_collectors_is_inert checks that a module
-- which loads but cannot create collectors answers not-live, keeps the
-- hooks silent and lets the raise through untouched.
function gb.test_a_registry_that_refuses_collectors_is_inert()
    t.assert_equals(broken_metrics.register(), false, 'the catalog is not live')
    broken_metrics.granted()
    broken_metrics.expired(1)
    local raised, err = pcall(broken_errors.new, broken_errors.STALE_TOKEN, 'a typed error')
    t.assert(not raised, 'the kind still raises')
    t.assert_equals(err.type, broken_errors.STALE_TOKEN.type,
                    'and the accounting did not replace it')
    t.assert_equals(broken_metrics.register(), false, 'and stays not live')
    t.assert_equals(next(broken.registered), nil, 'nothing is left registered')
    t.assert_equals(next(broken.bumps), nil, 'no bump reached the module')
end

-- test_a_creation_refusing_registry_leaves_the_lock_surface_alone checks
-- that the lock surface answers identically when the registry refuses
-- to create the catalog.
function gb.test_a_creation_refusing_registry_leaves_the_lock_surface_alone()
    assert_lock_answers(broken_core, broken_errors)
end

local bumping
local bumping_core
local bumping_errors
local bumping_metrics
local restore_bumping_dlm
local restore_bumping_metrics

go.before_all(function()
    bumping = fake_module()
    bumping.broken_where = 'inc'
    restore_bumping_metrics = package.loaded['metrics']
    package.loaded['metrics'] = bumping
    restore_bumping_dlm = swap_dlm()
    bumping_core = require('dlm.core')
    bumping_errors = require('dlm.errors')
    bumping_metrics = require('dlm.metrics')
end)

go.after_all(function()
    restore_bumping_dlm()
    package.loaded['metrics'] = restore_bumping_metrics
end)

-- test_collectors_that_raise_on_a_bump_are_inert checks that a bump
-- which raises reaches neither the hook nor the lock call.
function go.test_collectors_that_raise_on_a_bump_are_inert()
    t.assert_equals(bumping_metrics.register(), true, 'the catalog is live')
    t.assert_equals(count_keys(bumping.registered), #CATALOG,
                    'the six collectors are registered')

    bumping_metrics.granted()
    bumping_metrics.refreshed()
    bumping_metrics.released()
    bumping_metrics.expired(2)
    local raised, err = pcall(bumping_errors.new, bumping_errors.READ_ONLY, 'read only')
    t.assert(not raised, 'the kind still raises')
    t.assert_equals(err.type, bumping_errors.READ_ONLY.type,
                    'and the failed bump did not replace it')
    t.assert_equals(next(bumping.bumps), nil, 'no bump reached the broken collectors')
end

-- test_a_broken_registry_leaves_the_lock_surface_alone checks that the
-- lock surface answers identically when the collectors raise on a bump.
function go.test_a_broken_registry_leaves_the_lock_surface_alone()
    assert_lock_answers(bumping_core, bumping_errors)
end

-- The module loads and works but declares no collector labels: the five
-- unlabeled entries live and the labeled one stays inactive.
local unlabeled
local unlabeled_core
local unlabeled_errors
local unlabeled_metrics
local restore_unlabeled_dlm
local restore_unlabeled_metrics

gd.before_all(function()
    unlabeled = fake_module()
    unlabeled._VERSION = '1.2.0'
    restore_unlabeled_metrics = package.loaded['metrics']
    package.loaded['metrics'] = unlabeled
    restore_unlabeled_dlm = swap_dlm()
    unlabeled_core = require('dlm.core')
    unlabeled_errors = require('dlm.errors')
    unlabeled_metrics = require('dlm.metrics')
end)

gd.after_all(function()
    restore_unlabeled_dlm()
    package.loaded['metrics'] = restore_unlabeled_metrics
end)

-- test_a_module_without_label_declarations_publishes_the_rest checks
-- that below the label floor the five unlabeled entries stay live, no
-- labeled entry is created and raises change no observation.
function gd.test_a_module_without_label_declarations_publishes_the_rest()
    t.assert_equals(unlabeled_metrics.register(), true, 'the catalog is live')
    t.assert_equals(count_keys(unlabeled.registered), #CATALOG - 1,
                    'the five unlabeled entries are registered')
    t.assert(unlabeled.registered['dlm_errors_total'] == nil,
             'the labeled entry is never created')

    unlabeled_metrics.granted()
    unlabeled_metrics.granted()
    local raised, err = pcall(unlabeled_errors.new, unlabeled_errors.IN_USE, 'a conflict')
    t.assert(not raised, 'the kind still raises')
    t.assert_equals(err.type, unlabeled_errors.IN_USE.type,
                    'and the accounting did not replace it')
    t.assert_equals(unlabeled.bumps['dlm_locks_granted_total'], 2, 'the live counters bump')
    t.assert_equals(unlabeled.bumps['dlm_errors_total'], nil,
                    'the errors counter stays untouched')
end

-- test_an_unlabeled_module_leaves_the_lock_surface_alone checks that the
-- lock surface answers identically on a module below the label floor.
function gd.test_an_unlabeled_module_leaves_the_lock_surface_alone()
    assert_lock_answers(unlabeled_core, unlabeled_errors)
end

-- The module loads and works but reports something that is not a
-- version: no other setup reaches this, because every real module
-- reports a parsable one.
local unparsable
local unparsable_core
local unparsable_errors
local unparsable_metrics
local restore_unparsable_dlm
local restore_unparsable_metrics

gu.before_all(function()
    unparsable = fake_module()
    unparsable._VERSION = 'scm-1'
    restore_unparsable_metrics = package.loaded['metrics']
    package.loaded['metrics'] = unparsable
    restore_unparsable_dlm = swap_dlm()
    unparsable_core = require('dlm.core')
    unparsable_errors = require('dlm.errors')
    unparsable_metrics = require('dlm.metrics')
end)

gu.after_all(function()
    restore_unparsable_dlm()
    package.loaded['metrics'] = restore_unparsable_metrics
end)

-- test_a_module_that_reports_no_version_publishes_the_rest checks that a
-- module whose version cannot be read as major.minor is treated as
-- predating labels.
function gu.test_a_module_that_reports_no_version_publishes_the_rest()
    t.assert_equals(unparsable_metrics.register(), true, 'the catalog is live')
    t.assert_equals(count_keys(unparsable.registered), #CATALOG - 1,
                    'the five unlabeled entries are registered')
    t.assert(unparsable.registered['dlm_errors_total'] == nil,
             'the labeled entry is never created')

    unparsable_metrics.granted()
    unparsable_metrics.granted()
    local raised, err = pcall(unparsable_errors.new, unparsable_errors.IN_USE, 'a conflict')
    t.assert(not raised, 'the kind still raises')
    t.assert_equals(err.type, unparsable_errors.IN_USE.type,
                    'and the accounting did not replace it')
    t.assert_equals(unparsable.bumps['dlm_locks_granted_total'], 2, 'the live counters bump')
    t.assert_equals(unparsable.bumps['dlm_errors_total'], nil,
                    'the errors counter stays untouched')
end

-- test_an_unparsable_version_leaves_the_lock_surface_alone runs the
-- whole lock surface with the module reporting no readable version and
-- pins that the answers are the ones the healthy suites pin.
function gu.test_an_unparsable_version_leaves_the_lock_surface_alone()
    assert_lock_answers(unparsable_core, unparsable_errors)
end

-- The module loads and works but answers the version read with an
-- error: the refusal must land as "predating labels", not as an error
-- reaching a caller.
local refusing
local refusing_core
local refusing_errors
local refusing_metrics
local restore_refusing_dlm
local restore_refusing_metrics

gv.before_all(function()
    refusing = fake_module()
    refusing._VERSION = nil
    setmetatable(refusing, {__index = function(_, key)
        if key == '_VERSION' then
            error('the module refuses the version read', 0)
        end
    end})
    restore_refusing_metrics = package.loaded['metrics']
    package.loaded['metrics'] = refusing
    restore_refusing_dlm = swap_dlm()
    refusing_core = require('dlm.core')
    refusing_errors = require('dlm.errors')
    refusing_metrics = require('dlm.metrics')
end)

gv.after_all(function()
    restore_refusing_dlm()
    package.loaded['metrics'] = restore_refusing_metrics
end)

-- test_a_module_refusing_the_version_read_publishes_the_rest checks that
-- a module raising its own version read is treated as predating labels
-- and nothing escapes to a caller.
function gv.test_a_module_refusing_the_version_read_publishes_the_rest()
    t.assert_equals(refusing_metrics.register(), true, 'the catalog is live')
    t.assert_equals(count_keys(refusing.registered), #CATALOG - 1,
                    'the five unlabeled entries are registered')
    t.assert(refusing.registered['dlm_errors_total'] == nil,
             'the labeled entry is never created')

    refusing_metrics.granted()
    refusing_metrics.granted()
    local raised, err = pcall(refusing_errors.new, refusing_errors.IN_USE, 'a conflict')
    t.assert(not raised, 'the kind still raises')
    t.assert_equals(err.type, refusing_errors.IN_USE.type,
                    'and the refused read did not replace it')
    t.assert_equals(refusing.bumps['dlm_locks_granted_total'], 2, 'the live counters bump')
    t.assert_equals(refusing.bumps['dlm_errors_total'], nil,
                    'the errors counter stays untouched')
end

-- test_a_refusing_version_read_leaves_the_lock_surface_alone checks that
-- the lock surface answers identically when the module refuses the
-- version read.
function gv.test_a_refusing_version_read_leaves_the_lock_surface_alone()
    assert_lock_answers(refusing_core, refusing_errors)
end

-- The module loads, works and declares collector labels whatever the
-- build ships: the mirror of the unlabeled group, and the only setup
-- that pins the labeled accounting on every build.
local labeled
local labeled_core
local labeled_errors
local labeled_metrics
local restore_labeled_dlm
local restore_labeled_metrics

gl.before_all(function()
    labeled = fake_module()
    restore_labeled_metrics = package.loaded['metrics']
    package.loaded['metrics'] = labeled
    restore_labeled_dlm = swap_dlm()
    labeled_core = require('dlm.core')
    labeled_errors = require('dlm.errors')
    labeled_metrics = require('dlm.metrics')
end)

gl.after_all(function()
    restore_labeled_dlm()
    package.loaded['metrics'] = restore_labeled_metrics
end)

-- test_a_module_at_the_label_floor_accounts_each_kind_under_its_label
-- checks on a build-independent module that every raised kind bumps
-- exactly the observation under its own label and nothing else moves.
function gl.test_a_module_at_the_label_floor_accounts_each_kind_under_its_label()
    t.assert_equals(labeled_metrics.register(), true, 'the catalog is live')
    t.assert_equals(count_keys(labeled.registered), #CATALOG,
                    'the six collectors are registered')

    labeled_metrics.granted()
    t.assert_equals(labeled.bumps['dlm_locks_granted_total'], 1,
                    'an unlabeled hook lands under its own name')

    local kinds = dlm_kinds(labeled_errors)
    t.assert_equals(#kinds, 6, 'dlm raises six kinds')
    for _, entry in ipairs(kinds) do
        local raised = pcall(labeled_errors.new, entry.kind, 'accounted ' .. entry.name)
        t.assert(not raised, 'errors.new must raise')
        local key = observation_key('dlm_errors_total', {type = entry.kind.type})
        t.assert_equals(labeled.bumps[key], 1,
                        (entry.name .. ' must land once under type=' .. entry.kind.type))
    end

    local accounted = 0
    for key in pairs(labeled.bumps) do
        if key:match('^dlm_errors_total') then
            accounted = accounted + 1
        end
    end
    t.assert_equals(accounted, 6, 'each kind is its own observation')
    t.assert_equals(labeled.bumps['dlm_locks_granted_total'], 1,
                    'an error bumps no lock counter')
end

-- test_a_labeled_module_leaves_the_lock_surface_alone checks that the
-- lock surface answers identically when the module carries the labeled
-- entry.
function gl.test_a_labeled_module_leaves_the_lock_surface_alone()
    assert_lock_answers(labeled_core, labeled_errors)
end
