-- Integration tests for the deployment whose lock rows a garbage
-- collector prunes: three instances with roles.dlm and
-- roles.expirationd and one GC task over dlm_locks, booted verbatim
-- from the pairing example. The suite pins that every lock answer
-- survives the task, that a pass is cut at the dead prefix of the
-- expiry index, and that collection never cuts through a held lease.
local t = require('luatest')
local fiber = require('fiber')

local fixture = require('test.integration.cluster_fixture')

local g = t.group('dlm_gc_pairing')
local gs = t.group('dlm_gc_scratch')

local ACQUIRE = 'dlm.acquire'
local RELEASE = 'dlm.release'

local CALLER = 'app_user'
local CALLER_PASSWORD = 'secret'

-- FLOOR_TTL is the shortest lease the service accepts, HELD_TTL
-- outlives every wait in the suite, CARRIED_TTL outlives a crash.
local FLOOR_TTL = 1
local HELD_TTL = 60
local CARRIED_TTL = 3600

-- The sweep pin holds a lease for SWEEP_MINIMUM sweeps, and a collected
-- row must be gone within COLLECTION_LIMIT.
local SWEEP_MINIMUM = 4
local SOAK_SECONDS = 8
local REFRESH_INTERVAL = 0.2
local COLLECTION_LIMIT = 15

-- POST_PROMOTION_ALLOWANCE is the room a promoted master may spend
-- beyond SCAN_BOUND, the three-sweep bound the suite measures against:
-- it waits out expirationd's anti-conflict pause of 2 x max upstream
-- lag, and the suite needs its own moment to see the delete through
-- replication. Naming it beats a wait cap wide enough to hide a stuck
-- collector.
local PROMOTION_TIMEOUT = 30
local POST_PROMOTION_ALLOWANCE = 15

-- SWEEP_MARGIN is the room left between a lease's expiry and the sweep
-- that would collect it, taken from an observed sweep rather than
-- guessed: it keeps a corpse takeover ahead of the collector at any
-- phase. TAKEOVER_PATIENCE is the timeout that takeover CALL carries.
local SWEEP_MARGIN = 0.45
local TAKEOVER_PATIENCE = 3

-- How long the scratch predicate holds its decision open past a refresh
-- tick.
local PREDICATE_YIELD = 0.3

-- gc_task reads the GC task the example declares out of the decoded
-- config: its name, its sweep period, the field of a dlm_locks tuple it
-- points at, and the cutter it names.
local function gc_task(example)
    local conf = example.roles_cfg['roles.expirationd']
    local name, task
    for task_name, task_conf in pairs(conf) do
        if task_name ~= 'cfg' then
            assert(name == nil, 'the example declares one GC task')
            assert(task_conf.space == 'dlm_locks',
                   'the documented GC task runs over dlm_locks')
            name, task = task_name, task_conf
        end
    end
    assert(name ~= nil, 'the example declares a GC task')
    local options = task.options
    return name, options.full_scan_delay, options.args.time_create_field,
        options.iterate_with
end

-- The suite measures against what the configuration declares, never
-- against a restated constant.
local LEASE_FIELDS = {'name', 'token', 'expires_at', 'acquired_at'}
local TASK_NAME, SCAN_DELAY, SCAN_BOUND, LEASE_AT, CUTTER

local function read_example(example)
    local name, scan_delay, lease_field, iterate_with = gc_task(example)
    TASK_NAME, SCAN_DELAY, CUTTER = name, scan_delay, iterate_with
    SCAN_BOUND = 3 * SCAN_DELAY
    for index_number, candidate in ipairs(LEASE_FIELDS) do
        if candidate == lease_field then
            LEASE_AT = index_number
        end
    end
    assert(LEASE_AT ~= nil,
           ('the example points the GC task at %q, which is no dlm_locks field'):format(lease_field))
    return name, scan_delay
end

local function ro_answer(srv)
    return tostring(srv:eval('return box.info.ro'))
end

-- find_rw waits for exactly one writable instance among the servers
-- handed in and returns it.
local function find_rw(servers, timeout)
    local rw
    fixture.wait_until(function()
        rw = nil
        local writable = 0
        for _, srv in ipairs(servers) do
            if ro_answer(srv) == 'false' then
                rw = srv
                writable = writable + 1
            end
        end
        return writable == 1
    end, 'exactly one of the instances to be elected RW', timeout)
    return rw
end

local function survivors_of(servers, dead)
    local survivors = {}
    for _, srv in ipairs(servers) do
        if srv ~= dead then
            survivors[#survivors + 1] = srv
        end
    end
    return survivors
end

-- row_of hands back the holder token and the lease left on a lock name
-- as one instance's own copy shows it.
local function row_of(srv, name)
    local row = srv:eval([[
        local tuple = box.space.dlm_locks:get(...)
        if tuple == nil then
            return nil
        end
        return {tuple[2], tuple[3]}
    ]], {name})
    if row == nil then
        return {present = false}
    end
    return {present = true, token = row[1],
            lease_left = row[2] - srv:eval('return require("fiber").time()')}
end

local function row_present(srv, name)
    return row_of(srv, name).present
end

-- lease_deadline hands back the epoch instant the row of `name` says the
-- lease dies, and nil once the row is gone. It is the clock the sweep
-- decides on and the clock dlm stamps with, so a pin measured against it
-- needs no client-side clock.
local function lease_deadline(srv, name)
    return srv:eval([[
        local tuple = box.space.dlm_locks:get(...)
        return tuple ~= nil and tuple[3] or nil
    ]], {name})
end

-- consulted_by_task reads the task's own counter of tuples it decided.
-- The suite never drives the collector, it only reads what the collector
-- reported about the passes the example's own full_scan_delay drives.
local function consulted_by_task(srv)
    return tonumber(srv:eval([[
        local stats = require('expirationd').stats(...)
        return stats ~= nil and stats.checked_count or nil
    ]], {TASK_NAME}))
end

-- dead_prefix_is_clear asks whether the expiry index holds any row a
-- sweep could decide collectable right now.
local function dead_prefix_is_clear(srv)
    return srv:eval([[
        local first = box.space.dlm_locks.index.expires_at_idx:min()
        if first == nil then
            return true
        end
        return first[3] > require('fiber').time()
    ]])
end

local function wait_row_present(srv, name)
    fixture.wait_until(function()
        return row_present(srv, name)
    end, ('the row %q to reach %s'):format(name, srv.alias))
end

local function wait_row_gone(servers, name, timeout)
    fixture.wait_until(function()
        for _, srv in ipairs(servers) do
            if row_present(srv, name) then
                return false
            end
        end
        return true
    end, ('the row %q to be collected from every instance'):format(name), timeout)
end

-- refresh_while_sweeping holds a lease for `seconds` and refreshes it every
-- REFRESH_INTERVAL, counting every moment the name was free or no longer
-- the caller's while the lease should have been alive. It hands the count
-- back with the last answer, so a pin can tell a collected row from a
-- superseded token.
local function refresh_while_sweeping(cn, servers, name, token, ttl, seconds)
    local lost, last_answer = 0, nil
    local until_at = fiber.time() + seconds
    while fiber.time() < until_at do
        local ok, res = pcall(cn.call, cn, ACQUIRE, {name, ttl, {token = token}})
        if ok and type(res) == 'table' and res.token == token then
            last_answer = res
            for _, srv in ipairs(servers) do
                local row = row_of(srv, name)
                if not row.present or row.token ~= token then
                    lost = lost + 1
                end
            end
        else
            lost = lost + 1
            last_answer = res
        end
        fiber.sleep(REFRESH_INTERVAL)
    end
    return lost, last_answer
end

-- predicate_source installs a deciding predicate whose verdict is taken
-- before a yield and acted on after it, and starts a task over dlm_locks
-- with atomic_iteration. The verdict ignores the row's real state, which
-- is the interleaving the safety rule is about, so its counters show how
-- often it found a lease held and how often it decided a held one
-- collectable - that is what tells a consulted predicate from a task that
-- never got as far as deciding.
local function predicate_source(yield_seconds)
    return ([[
        local fiber = require('fiber')
        _G.gc_test_predicate = {consulted = 0, held = 0, decided = 0}

        local function gc_test_is_expired(args, tuple)
            local state = _G.gc_test_predicate
            local lease = tuple[3] - fiber.time()
            state.consulted = state.consulted + 1
            if lease > 0 then
                state.held = state.held + 1
            end
            fiber.sleep(%s)
            if lease > 0 then
                state.decided = state.decided + 1
            end
            return true
        end

        local expirationd = require('expirationd')
        -- expirationd.task() raises for an unknown name.
        if not pcall(expirationd.task, 'gc-scratch-task') then
            expirationd.start('gc-scratch-task', 'dlm_locks',
                              gc_test_is_expired,
                              {atomic_iteration = true,
                               full_scan_delay = 1})
        end
        return true
    ]]):format(yield_seconds)
end

g.before_all(function()
    g.example = fixture.gc_example()
    read_example(g.example)
    local cfg = fixture.add_harness_superuser(table.deepcopy(g.example))
    g.cluster = fixture.start_cluster('expirationd', cfg)
    g.servers = {g.cluster['dlm-gc-1'], g.cluster['dlm-gc-2'], g.cluster['dlm-gc-3']}
    g.rw = find_rw(g.servers)
    g.caller = fixture.connect(g.rw, CALLER, CALLER_PASSWORD)
end)

g.after_all(function()
    if g.caller ~= nil then
        pcall(g.caller.close, g.caller)
        g.caller = nil
    end
    fixture.stop_cluster(g.cluster)
    g.cluster, g.rw, g.servers = nil, nil, nil
end)

-- test_the_gc_example_boots_the_pairing checks that the pairing is the
-- README block carrying a roles.expirationd task, separate from the
-- blocks the other suites boot, and that the booted cluster brings up
-- the dlm surface, the expiry index and the cutter the task names.
function g.test_the_gc_example_boots_the_pairing()
    local solo = fixture.single_node_example()
    local replicaset = fixture.replicaset_example()
    t.assert(next(solo.groups) ~= nil,
             'the single-node suite still finds exactly one block to boot')
    t.assert(next(replicaset.groups) ~= nil,
             'the replicaset suite still finds exactly one block to boot')
    t.assert(replicaset.roles_cfg == nil,
             'the plain replicaset block carries no expirationd task')

    local names = {}
    for _, group in pairs(g.example.groups) do
        for _, replicaset_cfg in pairs(group.replicasets) do
            for name, instance in pairs(replicaset_cfg.instances) do
                names[name] = instance.iproto.listen[1].uri
            end
        end
    end
    t.assert_equals(names, {
        ['dlm-gc-1'] = '127.0.0.1:3321',
        ['dlm-gc-2'] = '127.0.0.1:3322',
        ['dlm-gc-3'] = '127.0.0.1:3323',
    }, 'the pairing example names three instances at its own URIs')
    t.assert_equals(g.example.roles, {'roles.dlm', 'roles.expirationd'},
                    'the pairing example enables both roles once at the top level')
    t.assert(TASK_NAME ~= 'cfg' and TASK_NAME ~= nil,
             'the extracted GC task is a task entry')
    t.assert_equals(LEASE_AT, 3, 'the pairing example points the GC task at expires_at')
    t.assert_equals(CUTTER, 'dlm.iterate_expired',
                    'the pairing example names the cutter dlm installs')

    for _, srv in ipairs(g.servers) do
        fixture.wait_until(function()
            return srv:eval([[
                return box.space.dlm_locks ~= nil
                    and box.func['dlm.acquire'] ~= nil
                    and box.func['dlm.release'] ~= nil
                    and box.space.dlm_locks.index.expires_at_idx ~= nil
            ]])
        end, ('the dlm surface and its expiry index to reach %s'):format(srv.alias))
        -- The expiry index is dlm's own schema, replicated with the
        -- space.
        t.assert(srv:eval([[
            local index = box.space.dlm_locks.index.expires_at_idx
            return index.unique == false and index.parts[1].fieldno == 3
                and index.type == 'TREE'
        ]]), ('%s: the expiry index is non-unique over expires_at'):format(srv.alias))
        t.assert(srv:grep_log('expirationd', math.huge) ~= nil,
                 ('%s: the expirationd role reports itself in the log'):format(srv.alias))
        -- The worker resolves the cutter every time it starts, so an
        -- instance that installed the name late would idle the pass and
        -- report an unresolved function instead.
        t.assert(srv:grep_log('not loaded', math.huge) == nil,
                 ('%s: boot resolved the cutter the task names'):format(srv.alias))
    end
    t.assert_equals(g.rw:eval('return box.info.ro'), false,
                    'the GC example elects exactly one writable instance')
end

-- test_a_held_lock_survives_several_sweeps checks that the documented
-- task leaves a live lease alone: IN_USE to an intruder across four
-- sweep periods, the row present on all three instances afterwards, and
-- its holder able to release it.
function g.test_a_held_lock_survives_several_sweeps()
    local taken = g.caller:call(ACQUIRE, {'gc-held', HELD_TTL, {token = 'H'}})
    t.assert_equals(taken.token, 'H')

    local until_at = fiber.time() + SWEEP_MINIMUM * SCAN_DELAY
    local sweeps = 0
    while fiber.time() < until_at do
        fixture.call_error(g.caller, ACQUIRE,
                           {'gc-held', HELD_TTL, {token = 'intruder'}}, 'IN_USE', 2)
        sweeps = sweeps + 1
        fiber.sleep(SCAN_DELAY)
    end
    t.assert(sweeps >= 3, ('the window covered %d sweeps, need at least 3'):format(sweeps))

    for _, srv in ipairs(g.servers) do
        t.assert(row_present(srv, 'gc-held'),
                 ('%s: the held row is still there after %d sweeps'):format(srv.alias, sweeps))
    end
    t.assert(g.caller:call(RELEASE, {'gc-held', 'H'}) == nil,
             'release returns NULL on the master')
    for _, srv in ipairs(g.servers) do
        fixture.wait_until(function()
            return not row_present(srv, 'gc-held')
        end, ('the released row to disappear from %s'):format(srv.alias))
    end
end

-- test_the_sweeps_collect_an_inert_row checks that an expired row goes
-- away everywhere and that dlm frees the name before the collector
-- reaches the corpse. The sweep phase is not guessed: a sacrificial row's
-- collection marks a pass the suite watched, the measured row is taken
-- one sweep period later and SWEEP_MARGIN before the next, and the
-- takeover is a CALL carrying the service's own patience, which wakes at
-- the expiry instant the row carries.
function g.test_the_sweeps_collect_an_inert_row()
    local marker = 'gc-inert-marker'
    local marked = g.caller:call(ACQUIRE, {marker, FLOOR_TTL, {token = 'M'}})
    t.assert_equals(marked.token, 'M')
    wait_row_gone({g.rw}, marker, COLLECTION_LIMIT)
    local next_sweep_at = fiber.time() + SCAN_DELAY

    fiber.sleep(next_sweep_at - SWEEP_MARGIN - fiber.time())
    local taken = g.caller:call(ACQUIRE, {'gc-inert', FLOOR_TTL, {token = 'old'}})
    t.assert_equals(taken.token, 'old')
    local expiry_at = lease_deadline(g.rw, 'gc-inert')
    t.assert(expiry_at ~= nil, 'the taken row is the row of its name')

    local takeover = fixture.timed_call(g.caller, ACQUIRE,
                                        {'gc-inert', FLOOR_TTL,
                                         {token = 'new', timeout = TAKEOVER_PATIENCE}})
    t.assert(takeover.ok,
             ('a foreign token takes an inert name over, got: %s'):format(tostring(takeover.res)))
    t.assert_equals(takeover.res.token, 'new')
    local landed = takeover.finished - expiry_at
    t.assert(landed > -0.05 and landed < SWEEP_MARGIN,
             ('the takeover reached the name at the lease instant it died, %s s after, ')
             .. ('the sweep that could take the corpse is %s s later'):format(landed, SWEEP_MARGIN - landed))
    local row = row_of(g.rw, 'gc-inert')
    t.assert(row.present and row.token == 'new',
             'the name is still occupied in the space when dlm hands it to its new holder')

    -- The replacement goes inert on the same rule, so the collector is
    -- left with a corpse.
    local replaced_at = lease_deadline(g.rw, 'gc-inert')
    wait_row_gone(g.servers, 'gc-inert', COLLECTION_LIMIT)
    t.assert(fiber.time() - replaced_at < SCAN_BOUND + 2,
             ('the corpse was collected within three sweeps of its expiry, %s s after')
             :format(fiber.time() - replaced_at))

    local again = g.caller:call(ACQUIRE, {'gc-inert', FLOOR_TTL, {token = 'old'}})
    t.assert_equals(again.token, 'old', 'the token survives collection')
    t.assert(g.caller:call(RELEASE, {'gc-inert', 'old'}) == nil,
             'the carried token releases the re-taken lock')
    for _, srv in ipairs(g.servers) do
        fixture.wait_until(function()
            return not row_present(srv, 'gc-inert')
        end, ('the released row to disappear from %s'):format(srv.alias))
    end
end

-- test_a_sweep_reads_only_the_dead_prefix checks that the collector
-- bounds each pass on the expiry index instead of walking the whole
-- space, counted by the task itself: with nothing dead a pass decides
-- none, with one inert row among live leases it decides that row alone.
function g.test_a_sweep_reads_only_the_dead_prefix()
    t.assert(dead_prefix_is_clear(g.rw),
             'the space starts with nothing a sweep could collect')
    local live = {}
    for i = 1, 8 do
        live[#live + 1] = g.caller:call(ACQUIRE,
                                        {('gc-bounded-%d'):format(i), HELD_TTL,
                                         {token = ('L%d'):format(i)}}).token
    end

    local quiet = consulted_by_task(g.rw)
    fiber.sleep(SCAN_DELAY + 0.5)
    local per_pass = consulted_by_task(g.rw) - quiet
    t.assert_equals(per_pass, 0,
                    ('a sweep over live leases decided %s rows, and the space holds %s')
                    :format(per_pass, #live))

    local inert = g.caller:call(ACQUIRE, {'gc-bounded-inert', FLOOR_TTL, {token = 'I'}})
    t.assert_equals(inert.token, 'I')
    local before_inert = consulted_by_task(g.rw)
    wait_row_gone(g.servers, 'gc-bounded-inert', COLLECTION_LIMIT)
    local decided = consulted_by_task(g.rw) - before_inert
    t.assert_equals(decided, 1,
                    ('the pass that collected the inert row decided %s rows out of %s')
                    :format(decided, #live + 1))

    for i, token in ipairs(live) do
        t.assert(g.caller:call(RELEASE, {('gc-bounded-%d'):format(i), token}) == nil,
                 'a live lease beside the cut is untouched')
    end
end

-- test_the_wire_answers_stay_themselves_with_the_task_running re-runs the
-- documented wire answers against this cluster rather than trusting the
-- other suites.
function g.test_the_wire_answers_stay_themselves_with_the_task_running()
    local held = g.caller:call(ACQUIRE, {'gc-wire-held', HELD_TTL, {token = 'W'}})
    t.assert_equals(held.token, 'W')

    fixture.call_error(g.caller, ACQUIRE, {'gc-wire-held', HELD_TTL, {token = 'x'}},
                       'IN_USE', 2)
    local refreshed = g.caller:call(ACQUIRE, {'gc-wire-held', HELD_TTL, {token = 'W'}})
    t.assert_equals(refreshed.token, 'W', 'a refresh with the own token is idempotent')
    fixture.call_error(g.caller, RELEASE, {'gc-wire-held', 'x'}, 'STALE_TOKEN', 4)

    local short = g.caller:call(ACQUIRE, {'gc-wire-expired', FLOOR_TTL, {token = 'E'}})
    t.assert_equals(short.token, 'E')
    fiber.sleep(FLOOR_TTL + 0.3)
    fixture.call_error(g.caller, RELEASE, {'gc-wire-expired', 'E'}, 'NOT_FOUND', 3)
    fixture.call_error(g.caller, RELEASE, {'gc-wire-absent', 'T'}, 'NOT_FOUND', 3)

    fixture.call_error(g.caller, ACQUIRE, {'gc-wire-bad'}, 'ILLEGAL_PARAMS', 1)
    fixture.call_error(g.caller, ACQUIRE, {'gc-wire-bad', 0}, 'ILLEGAL_PARAMS', 1)
    fixture.call_error(g.caller, ACQUIRE, {string.rep('n', 256), HELD_TTL},
                       'ILLEGAL_PARAMS', 1)
    fixture.call_error(g.caller, RELEASE, {'gc-wire-held', 'W', 'extra'},
                       'ILLEGAL_PARAMS', 1)

    t.assert(g.caller:call(RELEASE, {'gc-wire-held', 'W'}) == nil,
             'the wire probes left the held lock where the caller took it')
    wait_row_gone({g.rw}, 'gc-wire-expired', COLLECTION_LIMIT)
end

-- test_a_refreshed_lease_is_never_cut_through pins the rule the documented
-- shape rests on: the read that decides a row is inert and the delete that
-- follows it are not separated by a yield.
function g.test_a_refreshed_lease_is_never_cut_through()
    local taken = g.caller:call(ACQUIRE, {'gc-soak', FLOOR_TTL, {token = 'S'}})
    t.assert_equals(taken.token, 'S')

    local lost, answer = refresh_while_sweeping(g.caller, g.servers, 'gc-soak',
                                                'S', FLOOR_TTL, SOAK_SECONDS)
    t.assert_equals(lost, 0, ('the sweeps never cut the held lease, last answer %s')
                        :format(tostring(answer and answer.token or answer)))
    local row = row_of(g.rw, 'gc-soak')
    t.assert(row.present and row.token == 'S',
             'the row is present with the soak token after the soak')
    t.assert(g.caller:call(RELEASE, {'gc-soak', 'S'}) == nil,
             'the soak token still fences the lock after the sweeps')
    for _, srv in ipairs(g.servers) do
        fixture.wait_until(function()
            return not row_present(srv, 'gc-soak')
        end, ('the released row to disappear from %s'):format(srv.alias))
    end
end

-- test_a_promoted_master_collects_without_a_reload checks that the example
-- declares no is_master_only: the instance elected after a SIGKILL of the
-- master collects with no config reload and without the test calling
-- expirationd, and leaves the live lock taken beside it alone.
function g.test_a_promoted_master_collects_without_a_reload()
    local carried = g.caller:call(ACQUIRE, {'gc-carried', CARRIED_TTL, {token = 'PT'}})
    t.assert_equals(carried.token, 'PT')
    local standbys = survivors_of(g.servers, g.rw)
    for _, srv in ipairs(standbys) do
        wait_row_present(srv, 'gc-carried')
    end

    g.rw.process:kill(9)
    local promoted = find_rw(standbys, PROMOTION_TIMEOUT)
    t.assert_equals(promoted:eval('return box.info.election.state'), 'leader',
                    ('%s: the promoted survivor is the elected leader'):format(promoted.alias))

    local cn = fixture.connect(promoted, CALLER, CALLER_PASSWORD)
    cn:call(ACQUIRE, {'gc-after-failover', FLOOR_TTL, {token = 'F'}})
    cn:call(ACQUIRE, {'gc-live-after-failover', HELD_TTL, {token = 'L'}})
    for _, srv in ipairs(standbys) do
        wait_row_present(srv, 'gc-after-failover')
    end
    local inert_at = lease_deadline(promoted, 'gc-after-failover')
    t.assert(inert_at ~= nil, 'the inert row is present on the promoted master')

    -- The wait cap is the same bound as the measured assertion, so a
    -- collector that stopped working fails the assertion rather than a
    -- loose timeout.
    local limit = SCAN_BOUND + POST_PROMOTION_ALLOWANCE + 3
    wait_row_gone(standbys, 'gc-after-failover', limit)
    local collected_after = fiber.time() - inert_at
    t.assert(collected_after < SCAN_BOUND + POST_PROMOTION_ALLOWANCE,
             ('the promoted master collected the inert row %s s after its expiry, ')
             .. ('against a bound of %s s'):format(collected_after,
                                                   SCAN_BOUND + POST_PROMOTION_ALLOWANCE))
    for _, srv in ipairs(standbys) do
        t.assert(row_present(srv, 'gc-live-after-failover'),
                 ('%s: the live lock taken beside it survives'):format(srv.alias))
    end
    t.assert(cn:call(RELEASE, {'gc-live-after-failover', 'L'}) == nil,
             'the promoted master answers the live lock it collected beside')
    t.assert(cn:call(RELEASE, {'gc-carried', 'PT'}) == nil,
             'the lease carried across the crash survives collection and releases')
    cn:close()

    g.servers, g.rw = standbys, promoted
    g.caller:close()
    g.caller = nil
end

-- test_a_dropped_space_leaves_the_procedures_and_the_task_alive checks the
-- gap left by dlm.free(): the wire surface keeps answering NOT_INITIALIZED
-- while the space is gone, and expirationd reports and retries the missing
-- space by itself.
function g.test_a_dropped_space_leaves_the_procedures_and_the_task_alive()
    local cn = fixture.connect(g.rw, CALLER, CALLER_PASSWORD)
    local missing_space = 'Space with name dlm_locks does not exist'
    local warnings_before = fixture.count_log_lines(g.rw, missing_space)

    g.rw:eval("require('dlm').free()")
    fixture.wait_until(function()
        return g.rw:eval('return box.space.dlm_locks') == nil
    end, 'the lock space to be dropped')

    fixture.call_error(cn, ACQUIRE, {'gc-free-probe', HELD_TTL}, 'NOT_INITIALIZED', 5)
    fixture.call_error(cn, RELEASE, {'gc-free-probe', 'T'}, 'NOT_INITIALIZED', 5)
    t.assert_equals(g.rw:eval("return box.info.status == 'running'"), true,
                    'the master keeps running with the space gone')
    t.assert(g.rw:grep_log('expirationd', math.huge) ~= nil,
             'the expirationd role is still there in the master log')

    fixture.wait_until(function()
        return fixture.count_log_lines(g.rw, missing_space) > warnings_before
    end, ('%s: expirationd to report and retry the dropped space by itself')
             :format(g.rw.alias), COLLECTION_LIMIT)

    g.rw:eval("require('dlm').init()")
    fixture.wait_until(function()
        return g.rw:eval('return box.space.dlm_locks ~= nil')
    end, 'the lock space to come back')
    local taken = cn:call(ACQUIRE, {'gc-after-init', HELD_TTL, {token = 'A'}})
    t.assert_equals(taken.token, 'A')
    t.assert(cn:call(RELEASE, {'gc-after-init', 'A'}) == nil,
             'the surface answers again once the space is recreated')
    cn:close()
end

gs.before_all(function()
    -- The documented block with its GC task declaration taken out and one
    -- instance kept, so the suite builds the task itself and nothing else
    -- collects.
    local cfg = fixture.add_harness_superuser(table.deepcopy(fixture.gc_example()))
    cfg.roles_cfg = nil
    local first
    for _, group in pairs(cfg.groups) do
        for _, replicaset in pairs(group.replicasets) do
            for name in pairs(replicaset.instances) do
                if first == nil or name < first then
                    first = name
                end
            end
        end
    end
    for _, group in pairs(cfg.groups) do
        for _, replicaset in pairs(group.replicasets) do
            for name in pairs(replicaset.instances) do
                if name ~= first then
                    replicaset.instances[name] = nil
                end
            end
        end
    end
    gs.cluster = fixture.start_cluster('expirationd_scratch', cfg)
    gs.srv = gs.cluster[first]
    gs.rw = find_rw({gs.srv})
    gs.caller = fixture.connect(gs.rw, CALLER, CALLER_PASSWORD)
end)

gs.after_all(function()
    if gs.srv ~= nil then
        pcall(gs.srv.eval, gs.srv, [[
            pcall(function() require('expirationd').kill('gc-scratch-task') end)
            return true
        ]])
    end
    if gs.caller ~= nil then
        pcall(gs.caller.close, gs.caller)
        gs.caller = nil
    end
    fixture.stop_cluster(gs.cluster)
    gs.cluster, gs.srv, gs.rw = nil, nil, nil
end)

-- test_a_yielding_predicate_with_atomic_iteration_keeps_a_live_lease
-- checks the shape README names as a caveat: a task that decides from a
-- read separated from the delete by a yield, with atomic_iteration set,
-- must leave a concurrently refreshed lease in place. The suite never
-- asserts that a live lock is erased.
function gs.test_a_yielding_predicate_with_atomic_iteration_keeps_a_live_lease()
    t.assert_equals(gs.srv:eval('return box.info.ro'), false,
                    'the single instance of the scratch cluster is writable')
    t.assert_equals(gs.srv:eval('return box.cfg.memtx_use_mvcc_engine'), true,
                    'the block already enables the MVCC engine the caveat relies on')
    t.assert_equals(gs.srv:eval("return require('expirationd').tasks()"), {},
                    'the scratch cluster declares no GC task of its own')

    local taken = gs.caller:call(ACQUIRE, {'gc-scratch', FLOOR_TTL, {token = 'Y'}})
    t.assert_equals(taken.token, 'Y')

    gs.srv:eval(predicate_source(PREDICATE_YIELD))

    local lost, answer = refresh_while_sweeping(gs.caller, {gs.srv}, 'gc-scratch',
                                                'Y', FLOOR_TTL, SOAK_SECONDS)

    local decided = gs.srv:eval([[
        local state = _G.gc_test_predicate or {}
        local stats = require('expirationd').stats('gc-scratch-task')
        return {state.consulted or 0, state.held or 0, state.decided or 0,
                stats and stats.checked_count or 0}
    ]])
    t.assert(decided[1] > 0,
             ('the scratch task must have consulted its predicate, got %s'):format(decided[1]))
    t.assert(decided[2] > 0,
             ('the predicate must have found the lease held, got %s of %s reads')
                 :format(decided[2], decided[1]))
    t.assert(decided[3] > 0,
             ('the predicate must have decided a held lease collectable across the yield, got %s')
                 :format(decided[3]))
    t.assert(decided[4] > 0, ('the scratch task must have checked rows, got %s')
                                :format(decided[4]))

    t.assert_equals(lost, 0, ('the batch that raced a refresh must not cost the lease, last answer %s')
                        :format(tostring(answer and answer.token or answer)))
    local row = row_of(gs.srv, 'gc-scratch')
    t.assert(row.present and row.token == 'Y',
             'the live lease is present with its own token after the soak')
    t.assert(row.lease_left > 0,
             ('the surviving lease is still in force, %s s left'):format(row.lease_left))
    t.assert(gs.caller:call(RELEASE, {'gc-scratch', 'Y'}) == nil,
             'the holder still fences its lock after the aborted batches')
end
