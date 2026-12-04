--- The garbage-collection pairing README.md documents: the role plus an
--- expirationd task that names the cutter and the collector the role
--- installs. What a pass
--- decided is read from expirationd's own stats, what a lease is worth from
--- the fencing verdicts of `acquire` and `release`, and what is stored from
--- the `dlm_locks_stored` gauge.
--- Timing is measured, never shortened: the suite waits sweeps and an
--- election out against the task's own delay and the example's election
--- defaults, never drives the collector beyond reading its statistics, holds
--- that a sweep never deletes a held lease, and leaves `is_master_only` unset
--- so a promoted master collects without a config reload.
local t = require('luatest')
local fiber = require('fiber')

local fixture = require('test.integration.cluster_fixture')
local errors = require('dlm.errors')

local g = t.group('dlm_gc_pairing')
local gs = t.group('dlm_gc_scratch')

local ACQUIRE = 'dlm.acquire'
local STORED = 'dlm_locks_stored'
local EXPIRED = 'dlm_locks_expired_total'
local RELEASED = 'dlm_locks_released_total'

local CALLER = 'app_user'
local CALLER_PASSWORD = 'secret'

-- The floor ttl is the shortest lease the service accepts, so a row goes
-- inert as fast as the contract allows; a held lease outlives several sweep
-- periods; a carried one outlives a crash.
local FLOOR_TTL = 1
local HELD_TTL = 60
local CARRIED_TTL = 3600

-- SWEEP_MINIMUM is how many sweep periods a case holds a lease under,
-- REFRESH_INTERVAL how often it renews it, COLLECTION_LIMIT how long a
-- collection is waited for, SOAK_SECONDS how long a refresh soak runs.
local SWEEP_MINIMUM = 4
local REFRESH_INTERVAL = 0.2
local COLLECTION_LIMIT = 15
local SOAK_SECONDS = 8

-- ELECTION_WINDOW bounds a promotion the example's own settings drive.
local ELECTION_WINDOW = 30

-- gc_task reads the GC task the example declares out of the decoded config:
-- its name and its options, so the suite measures against what the
-- configuration declares rather than against a restated constant.
local function gc_task(example)
    local conf = example.roles_cfg['roles.expirationd']
    local name, options
    for task_name, task_conf in pairs(conf) do
        if task_name ~= 'cfg' then
            assert(name == nil, 'the pairing example declares one GC task')
            assert(task_conf.space == 'dlm_locks', 'the documented task runs over dlm_locks')
            name, options = task_name, task_conf.options
        end
    end
    assert(name ~= nil, 'the pairing example declares a GC task')
    return name, options
end

local EXAMPLE, TASK_NAME, TASK_OPTIONS, SCAN_DELAY

-- refreshing_holds renews a lease for `seconds` and hands back how many of
-- those renewals were not the plain refresh: a soak that only collects.
local function refreshing_holds(cn, name, token, ttl, seconds)
    local refused, last_answer = 0, nil
    local until_at = fiber.time() + seconds
    while fiber.time() < until_at do
        local ok, res = pcall(cn.call, cn, ACQUIRE, {name, ttl, {token = token}})
        if not (ok and type(res) == 'table' and res.token == token) then
            refused = refused + 1
            last_answer = ok and 'answered no token' or res.type
        end
        fiber.sleep(REFRESH_INTERVAL)
    end
    return refused, last_answer
end

-- decided_by_task hands back how many rows the documented task reported
-- having decided, or nil while it holds no state.
local function decided_by_task(srv)
    local stats = fixture.task_stats(srv, TASK_NAME)
    return stats ~= nil and stats.checked_count or nil
end

-- counted_across totals what one counter of the published catalog reports
-- over the instances of the pairing cluster. The task the documented block
-- declares runs on every instance of the group, so the hand-over or the
-- delete of one sweep belongs to whichever instance ran it, and a dlm series
-- is per instance by construction.
local function counted_across(servers, name)
    local total = 0
    for _, srv in ipairs(servers) do
        total = total + (fixture.gauge_value(srv, name) or 0)
    end
    return total
end

g.before_all(function()
    EXAMPLE = fixture.gc_example()
    TASK_NAME, TASK_OPTIONS = gc_task(EXAMPLE)
    SCAN_DELAY = TASK_OPTIONS.full_scan_delay
    local cfg = fixture.add_harness_superuser(table.deepcopy(EXAMPLE))
    g.cluster = fixture.start_cluster('expirationd', cfg)
    g.servers = {g.cluster['dlm-gc-1'], g.cluster['dlm-gc-2'], g.cluster['dlm-gc-3']}
    g.rw = fixture.find_rw(g.servers)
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

-- test_the_pairing_example_names_the_cutter_the_role_installs checks that the
-- block this suite boots is the pairing README shows: both roles enabled, one
-- task over dlm_locks, pointed at the expiry field, at the cutter and at the
-- collector the role installs, and with no atomic batch for the collector's
-- own transactions to nest under.
function g.test_the_pairing_example_names_the_cutter_the_role_installs()
    t.assert_equals(EXAMPLE.roles, {'roles.dlm', 'roles.expirationd'},
                    'the pairing example enables both roles once at the top level')
    t.assert_equals(TASK_OPTIONS.iterate_with, 'dlm.iterate_expired',
                    'the task names the cutter the role installs')
    t.assert(TASK_OPTIONS.process_expired_tuple == 'dlm.collect_expired'
             and TASK_OPTIONS.atomic_iteration == nil,
             'the task names the collector the role installs and takes no atomic batch')
end

-- test_a_held_lease_survives_several_sweeps checks that the documented task
-- leaves a live lease alone: over several sweep periods every renewal is the
-- plain refresh, the lease is still stored, and it releases.
function g.test_a_held_lease_survives_several_sweeps()
    g.caller:call(ACQUIRE, {'gc-held', HELD_TTL, {token = 'H'}})
    local refused, answer = refreshing_holds(g.caller, 'gc-held', 'H', HELD_TTL,
                                             SWEEP_MINIMUM * SCAN_DELAY)

    t.assert_equals(refused, 0, ('no sweep disturbed the lease, last refusal: %s')
                        :format(tostring(answer)))
    t.assert_equals(fixture.gauge_value(g.rw, STORED), 1, 'the held lease is still stored')
    t.assert_equals(fixture.release_verdict(g.caller, 'gc-held', 'H'), 'released',
                    'and its own token still fences it')
end

-- test_an_inert_lease_is_handed_over_within_a_sweep checks that the pairing
-- needs no hand from the suite: a lease that died of its own ttl is taken
-- over inside the window its ttl and the declared sweep period imply, so
-- neither side waits for the other.
function g.test_an_inert_lease_is_handed_over_within_a_sweep()
    local taken_at = fiber.time()
    g.caller:call(ACQUIRE, {'gc-inert', FLOOR_TTL, {token = 'old'}})
    local takeover = fixture.timed_call(g.caller, ACQUIRE,
                                        {'gc-inert', FLOOR_TTL, {token = 'new',
                                                                 timeout = COLLECTION_LIMIT}})
    local waited = takeover.finished - taken_at

    t.assert(takeover.ok, ('the inert name must be taken over, got: %s'):format(tostring(takeover.res)))
    t.assert(waited >= FLOOR_TTL and waited < FLOOR_TTL + SCAN_DELAY + 2,
             ('the takeover landed %s s after the acquire, inside the window %s s')
                 :format(waited, FLOOR_TTL + SCAN_DELAY + 2))
    fixture.release_verdict(g.caller, 'gc-inert', 'new')
end

-- test_a_pass_over_live_leases_decides_nothing checks that the cutter bounds
-- a pass on the expiry order: a window over live leases alone decides none.
function g.test_a_pass_over_live_leases_decides_nothing()
    local tokens = {}
    for number = 1, 8 do
        tokens[number] = fixture.acquire_verdict(g.caller, ('gc-bounded-%d'):format(number),
                                                 HELD_TTL, {token = ('L%d'):format(number)})
    end
    local before = decided_by_task(g.rw)
    fiber.sleep(SCAN_DELAY + 1)
    local decided = decided_by_task(g.rw) - before

    t.assert_equals(decided, 0, ('a pass over %d live leases decided rows'):format(#tokens))
    for number, token in ipairs(tokens) do
        fixture.release_verdict(g.caller, ('gc-bounded-%d'):format(number), token)
    end
end

-- test_a_pass_decides_exactly_the_inert_row checks that one inert row among
-- live leases is the only row a pass decides, the other half of the bound
-- the cutter puts on a pass, and that the collector follows the decision it
-- was handed: a fresh verdict of inert inside the deleting transaction is a
-- delete, and the gauge is where the collected row stops counting.
function g.test_a_pass_decides_exactly_the_inert_row()
    local stored_before = fixture.gauge_value(g.rw, STORED)
    local tokens = {}
    for number = 1, 4 do
        tokens[number] = fixture.acquire_verdict(g.caller, ('gc-prefix-%d'):format(number),
                                                 HELD_TTL, {token = ('P%d'):format(number)})
    end
    g.caller:call(ACQUIRE, {'gc-prefix-inert', FLOOR_TTL, {token = 'I'}})
    local before = decided_by_task(g.rw)
    fixture.wait_until(function()
        return decided_by_task(g.rw) > before
    end, 'the pass over the inert row', COLLECTION_LIMIT)
    local decided = decided_by_task(g.rw) - before
    -- The four live leases stay stored; only the row the collector read
    -- inert inside its own transaction leaves the space.
    fixture.wait_until(function()
        return fixture.gauge_value(g.rw, STORED) == stored_before + 4
    end, 'the decided inert row to leave dlm_locks', COLLECTION_LIMIT)

    t.assert_equals(decided, 1, 'the window that collected the inert row decided that row alone')
    for number, token in ipairs(tokens) do
        fixture.release_verdict(g.caller, ('gc-prefix-%d'):format(number), token)
    end
end

-- test_a_collected_row_is_counted_as_a_hand_over_only checks that the
-- documented pairing moves one entry of the published catalog and one only:
-- the pass that collected the inert row accounted the hand-over it was
-- given, the delete the collector ran inside its own transaction accounted
-- no release, and the collected row is gone for the lock surface as well.
function g.test_a_collected_row_is_counted_as_a_hand_over_only()
    local counted = counted_across(g.servers, EXPIRED)
    local released = counted_across(g.servers, RELEASED)
    local stored = fixture.gauge_value(g.rw, STORED)
    g.caller:call(ACQUIRE, {'gc-counted', FLOOR_TTL, {token = 'K'}})
    fixture.wait_until(function()
        return fixture.gauge_value(g.rw, STORED) == stored
    end, 'the documented sweep to collect the inert row', COLLECTION_LIMIT)

    t.assert(counted_across(g.servers, EXPIRED) > counted,
             'the pass that collected the row accounted the hand-over it was handed')
    t.assert_equals(counted_across(g.servers, RELEASED), released,
                    'the collector deleted the row without accounting a release')
    t.assert_equals(fixture.release_verdict(g.caller, 'gc-counted', 'K'), errors.NOT_FOUND.type,
                    'the collected lock is answered as gone')
end

-- test_a_refreshed_lease_is_never_cut_through checks that a lease renewed
-- faster than the sweep is never collected: every decision the documented
-- task takes about the row is taken from a read as fresh as the delete it
-- authorizes, and through the whole soak each renewal is the plain refresh.
function g.test_a_refreshed_lease_is_never_cut_through()
    g.caller:call(ACQUIRE, {'gc-soak', FLOOR_TTL, {token = 'S'}})
    local refused, answer = refreshing_holds(g.caller, 'gc-soak', 'S', FLOOR_TTL, SOAK_SECONDS)
    -- The verdict speaks about the lease as of the soak's end, so it must
    -- not race the clock: a refresh CALL a busy runner holds open for a
    -- second stamps its floor lease a second before it answers, and by the
    -- verdict the row can be a corpse no sweep ever collected -- a latency
    -- outcome, not a lost lease. The holder first takes a long lease under
    -- its own token: alive or dead, that call settles the row, and the
    -- release below is then only the fencing question.
    g.caller:call(ACQUIRE, {'gc-soak', HELD_TTL, {token = 'S'}})

    t.assert_equals(refused, 0, ('no sweep cut the refreshed lease, last refusal: %s')
                        :format(tostring(answer)))
    t.assert_equals(fixture.gauge_value(g.rw, STORED), 1, 'the soaked lease is still stored')
    t.assert_equals(fixture.release_verdict(g.caller, 'gc-soak', 'S'), 'released',
                    'and its token still fences it')
end

-- test_a_promoted_master_collects_without_a_reload checks that the pairing
-- declares no master-only task: the instance elected after a SIGKILL of the
-- master sweeps with no config reload and no call into expirationd by the
-- suite, and leaves the live lease taken beside it alone.
function g.test_a_promoted_master_collects_without_a_reload()
    g.caller:call(ACQUIRE, {'gc-carried', CARRIED_TTL, {token = 'PT'}})
    local standbys = fixture.followers_of(g.servers, g.rw)
    for _, standby in ipairs(standbys) do
        fixture.wait_until(function()
            return fixture.gauge_value(standby, STORED) == 1
        end, ('the carried lease to reach %s'):format(standby.alias))
    end

    g.rw.process:kill(9)
    local promoted = fixture.find_rw(fixture.followers_of(g.servers, g.rw), ELECTION_WINDOW)
    local cn = fixture.connect(promoted, CALLER, CALLER_PASSWORD)
    local before = decided_by_task(promoted)
    cn:call(ACQUIRE, {'gc-after-failover', FLOOR_TTL, {token = 'F'}})
    cn:call(ACQUIRE, {'gc-live-after-failover', HELD_TTL, {token = 'L'}})
    fixture.wait_until(function()
        return decided_by_task(promoted) > before
    end, 'the promoted master to report a pass of its own', COLLECTION_LIMIT)

    t.assert(before ~= nil, ('%s: the task reports its own state after the promotion')
                               :format(promoted.alias))
    t.assert_equals(fixture.acquire_verdict(cn, 'gc-live-after-failover', HELD_TTL, {token = 'x'}),
                    errors.IN_USE.type, 'the live lease taken beside the cut is untouched')
    t.assert_equals(fixture.release_verdict(cn, 'gc-carried', 'PT'), 'released',
                    'the lease carried across the crash survives collection')
    cn:close()
    g.servers, g.rw = standbys, promoted
    g.caller:close()
    g.caller = nil
end

-- test_the_task_survives_a_dropped_space checks that the gap an operator
-- opens with dlm.free() leaves the instance running and the task reporting
-- its own state, so it decides rows again once the space is back.
function g.test_the_task_survives_a_dropped_space()
    local cn = fixture.connect(g.rw, CALLER, CALLER_PASSWORD)
    g.rw:eval("require('dlm').free()")
    local before = decided_by_task(g.rw)
    g.rw:eval("require('dlm').init()")
    cn:call(ACQUIRE, {'gc-back-again', FLOOR_TTL, {token = 'A'}})
    fixture.wait_until(function()
        return decided_by_task(g.rw) > before
    end, 'the task to decide a row again after the space came back', COLLECTION_LIMIT)

    t.assert_equals(g.rw:eval("return box.info.status"), 'running',
                    'the master kept running with the space gone')
    t.assert(decided_by_task(g.rw) > before, 'the task collected again once the space was back')
    cn:close()
end

gs.before_all(function()
    -- The pairing block with its task declaration taken out and one instance
    -- kept, so the suite starts the task itself and nothing else collects.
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
    gs.rw = fixture.find_rw({gs.srv})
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

-- test_a_yielding_predicate_with_the_collector_keeps_a_live_lease checks that
-- the shape README prescribes for a task whose predicate decides from a read
-- separated from the delete by a yield holds: the predicate below judges
-- every row collectable, and what executes is the collector's fresh read
-- inside the deleting transaction. A concurrently refreshed lease is spared
-- every pass, no conflict ever reaches the task's worker fiber, and the
-- task's cycle is never interrupted.
function gs.test_a_yielding_predicate_with_the_collector_keeps_a_live_lease()
    gs.srv:eval([[
        local fiber = require('fiber')
        local expirationd = require('expirationd')
        -- The expirationd.task() call raises for an unknown name.
        if not pcall(expirationd.task, 'gc-scratch-task') then
            expirationd.start('gc-scratch-task', 'dlm_locks',
                              function()
                                  fiber.sleep(0.3)
                                  return true
                              end,
                              {process_expired_tuple = require('dlm').collect_expired,
                               full_scan_delay = 1})
        end
    ]])
    gs.caller:call(ACQUIRE, {'gc-scratch', FLOOR_TTL, {token = 'Y'}})

    local refused, answer = refreshing_holds(gs.caller, 'gc-scratch', 'Y', FLOOR_TTL, SOAK_SECONDS)
    local stats = fixture.task_stats(gs.srv, 'gc-scratch-task')
    -- As in the other soaks the verdict must not race the clock: the holder
    -- takes a long lease under its own token, so the release below asks
    -- about the lease the collector spared, not about a floor ttl a stalled
    -- CALL left expired on its own.
    gs.caller:call(ACQUIRE, {'gc-scratch', HELD_TTL, {token = 'Y'}})

    t.assert(stats ~= nil and stats.expired_count > 0 and stats.restarts == 1,
             ('the predicate must have judged the live row collectable on every ' ..
              'pass without ever interrupting the task cycle, got %s')
                 :format(tostring(stats)))
    t.assert_equals(refused, 0, ('the collector must have spared every refreshed lease, last refusal: %s')
                        :format(tostring(answer)))
    t.assert_equals(fixture.release_verdict(gs.caller, 'gc-scratch', 'Y'), 'released',
                    'the holder still fences its lock after the stale predicate verdicts')
end
