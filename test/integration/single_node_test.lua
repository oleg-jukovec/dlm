--- The single-node deployment README.md documents: one instance with an
--- election is a full deployment. The suite boots the documented fenced
--- YAML block verbatim and the same block with its failover declaration
--- removed as the negative control, and pins the durability the documented
--- election buys: a lock answer that survives an abrupt restart.
local t = require('luatest')
local fiber = require('fiber')

local fixture = require('test.integration.cluster_fixture')
local errors = require('dlm.errors')

local g = t.group('dlm_single_node')
local gr = t.group('dlm_single_node_restart')
local gn = t.group('dlm_single_node_no_election')

local ACQUIRE = 'dlm.acquire'
local RELEASE = 'dlm.release'
local TTL = 30
local STORED = 'dlm_locks_stored'

-- CALLER is the EXECUTE-granted account the documented example declares,
-- and every lock CALL here runs as it. The example names no superuser,
-- while the suite reads deployment facts off the instance, so the fixture
-- appends luatest's own superuser and changes nothing else.
local CALLER = 'app_user'
local CALLER_PASSWORD = 'secret'

-- BLIND_ROUNDS is how many immediate-acquire races one case drives: enough
-- that a lost race ending in anything but the published conflict shows up.
local BLIND_ROUNDS = 10

-- WAIT_PATIENCE is the patience the waiter race carries and DEADLINE_SLACK
-- the room a loaded runner gives the poll tick that reads a deadline: the
-- band the loser is answered in is derived from both, so the patience and
-- the band are one number.
local WAIT_PATIENCE = 5
local DEADLINE_SLACK = 0.6

-- blind_race runs one round of two acquires that carry no patience against
-- one another, and hands both answers back: a race Act that only collects.
local function blind_race(srv, name)
    local first, second = fixture.connect(srv, CALLER, CALLER_PASSWORD),
                          fixture.connect(srv, CALLER, CALLER_PASSWORD)
    local f1 = fiber.new(function()
        return fixture.timed_call(first, ACQUIRE, {name, TTL})
    end)
    local f2 = fiber.new(function()
        return fixture.timed_call(second, ACQUIRE, {name, TTL})
    end)
    f1:set_joinable(true)
    f2:set_joinable(true)
    local out1 = select(2, f1:join())
    local out2 = select(2, f2:join())
    first:close()
    second:close()
    return out1, out2
end

-- test_the_example_elects_a_leader checks that the lone instance the
-- documented example brings up is a writable elected leader.
function g.test_the_example_elects_a_leader()
    t.assert_equals(g.solo:eval('return box.info.election.state'), 'leader',
                    'the lone instance wins its own election')
    t.assert_equals(fixture.ro_answer(g.solo), 'false', 'and is not read-only')
end

-- test_the_example_owns_the_synchronous_queue checks that the instance owns
-- the synchronous-transaction queue an is_sync lock write needs.
function g.test_the_example_owns_the_synchronous_queue()
    t.assert_equals(g.solo:eval([[
        return box.info.synchro.queue.owner == box.info.id
    ]]), true, 'the elected instance owns the synchronous transaction queue')
end

-- test_the_example_enables_the_mvcc_engine checks that the documented block
-- turns on the engine the lock answers are decided under. box.cfg reads NULL
-- for the modern accessor on a config-booted instance, so the legacy name is
-- the one that shows the example's pin.
function g.test_the_example_enables_the_mvcc_engine()
    t.assert_equals(g.solo:eval('return box.cfg.memtx_use_mvcc_engine'), true,
                    'the example enables the MVCC engine')
end

-- test_the_example_answers_a_call checks that the role registered the surface
-- during the boot of the documented configuration.
function g.test_the_example_answers_a_call()
    t.assert_equals(fixture.acquire_verdict(g.caller, 'example-call', TTL, {token = 'T1'}), 'T1',
                    'a CALL the example grants is served')
    fixture.release_verdict(g.caller, 'example-call', 'T1')
end

-- test_an_acquire_on_the_example_mints_a_uuid_token checks that the
-- documented deployment mints a uuid token for a first acquire.
function g.test_an_acquire_on_the_example_mints_a_uuid_token()
    local taken = g.caller:call(ACQUIRE, {'solo-mint', TTL})
    t.assert_equals(#taken.token, 36, 'a fresh acquire mints a uuid token')
    fixture.release_verdict(g.caller, 'solo-mint', taken.token)
end

-- test_a_foreign_call_conflicts_on_the_example checks that the documented
-- deployment answers a second caller with the published conflict.
function g.test_a_foreign_call_conflicts_on_the_example()
    g.caller:call(ACQUIRE, {'solo-held', TTL, {token = 'H'}})
    t.assert_equals(fixture.acquire_verdict(g.caller, 'solo-held', TTL, {token = 'intruder'}),
                    errors.IN_USE.type, 'a foreign token is refused the held lease')
    fixture.release_verdict(g.caller, 'solo-held', 'H')
end

-- test_the_carried_token_refreshes_on_the_example checks that the same token
-- converges instead of conflicting.
function g.test_the_carried_token_refreshes_on_the_example()
    local taken = g.caller:call(ACQUIRE, {'solo-refresh', TTL, {token = 'H'}})
    t.assert_equals(fixture.acquire_verdict(g.caller, 'solo-refresh', TTL, {token = taken.token}),
                    taken.token, 'the carried token refreshes the lease')
    fixture.release_verdict(g.caller, 'solo-refresh', taken.token)
end

-- test_a_release_on_the_example_returns_nothing checks that the documented
-- deployment answers a release of a held lease with nothing.
function g.test_a_release_on_the_example_returns_nothing()
    g.caller:call(ACQUIRE, {'solo-release', TTL, {token = 'H'}})
    t.assert(g.caller:call(RELEASE, {'solo-release', 'H'}) == nil, 'a release answers nothing')
end

-- test_a_second_release_on_the_example_is_answered_not_found checks that a
-- released lease is gone rather than still answering its former holder.
function g.test_a_second_release_on_the_example_is_answered_not_found()
    g.caller:call(ACQUIRE, {'solo-twice', TTL, {token = 'H'}})
    g.caller:call(RELEASE, {'solo-twice', 'H'})
    t.assert_equals(fixture.release_verdict(g.caller, 'solo-twice', 'H'),
                    errors.NOT_FOUND.type, 'the same token is now refused the name')
end

-- test_an_expired_lease_on_the_example_is_taken_over_with_a_fresh_token
-- checks that a dead lease is free to take and mints a token of its own for
-- the new holder.
function g.test_an_expired_lease_on_the_example_is_taken_over_with_a_fresh_token()
    local first = g.caller:call(ACQUIRE, {'solo-expiry', 1})
    fiber.sleep(2)
    local second = g.caller:call(ACQUIRE, {'solo-expiry', TTL})
    t.assert(second.token ~= first.token and #second.token == 36,
             'the takeover of an expired lease mints a fresh token')
    t.assert_equals(fixture.release_verdict(g.caller, 'solo-expiry', first.token),
                    errors.STALE_TOKEN.type, 'the dead holder is fenced out of the name')
    fixture.release_verdict(g.caller, 'solo-expiry', second.token)
end

-- test_exactly_one_waiter_wins_a_race_on_the_example checks that the engine
-- the example enables keeps the read-confirmed decision honest under waiting
-- acquirers: exactly one is granted and the other is answered inside the
-- published tables.
function g.test_exactly_one_waiter_wins_a_race_on_the_example()
    g.caller:call(ACQUIRE, {'solo-race', TTL, {token = 'H'}})
    local waiting = {}
    for _, token in ipairs({'W1', 'W2'}) do
        local cn = fixture.connect(g.solo, CALLER, CALLER_PASSWORD)
        local f = fiber.new(function()
            return fixture.timed_call(cn, ACQUIRE, {'solo-race', TTL,
                                                    {token = token, timeout = WAIT_PATIENCE}})
        end)
        f:set_joinable(true)
        waiting[#waiting + 1] = {cn = cn, join = function()
            local _, out = f:join()
            return out
        end}
    end
    fiber.sleep(0.5)
    g.caller:call(RELEASE, {'solo-race', 'H'})

    local granted, refused = {}, {}
    for _, w in ipairs(waiting) do
        local out = w.join()
        w.cn:close()
        if out.ok then
            granted[#granted + 1] = out
        else
            refused[#refused + 1] = out
        end
    end
    t.assert_equals(#granted, 1, 'exactly one waiter may take the lock')
    t.assert_equals(#refused, 1, 'the other waiter loses')
    t.assert(refused[1].res.type == errors.IN_USE.type
             and refused[1].elapsed >= WAIT_PATIENCE
             and refused[1].elapsed <= WAIT_PATIENCE + DEADLINE_SLACK,
             'the loser is answered at its own deadline')
    fixture.release_verdict(g.caller, 'solo-race', granted[1].res.token)
end

-- test_exactly_one_acquirer_wins_a_blind_race_on_the_example checks that two
-- acquirers carrying no patience never both take a fresh name: over round
-- after round exactly one CALL grants and the other answers the published
-- conflict.
function g.test_exactly_one_acquirer_wins_a_blind_race_on_the_example()
    local rounds = {}
    for round = 1, BLIND_ROUNDS do
        rounds[round] = {blind_race(g.solo, ('solo-blind-%d'):format(round))}
    end
    local granted, wrong = 0, {}
    for round, outs in ipairs(rounds) do
        local won = 0
        for _, out in ipairs(outs) do
            if out.ok then
                won = won + 1
                fixture.release_verdict(g.caller, ('solo-blind-%d'):format(round), out.res.token)
            elseif out.res.type ~= errors.IN_USE.type then
                wrong[#wrong + 1] = ('round %d answered %s'):format(round, tostring(out.res.type))
            end
        end
        if won ~= 1 then
            wrong[#wrong + 1] = ('round %d granted %d'):format(round, won)
        end
        granted = granted + won
    end
    t.assert_equals(granted, BLIND_ROUNDS, 'each round grants exactly one CALL')
    t.assert_equals(wrong, {}, 'no round ends outside the published answers')
end

g.before_all(function()
    local cfg = fixture.add_harness_superuser(table.deepcopy(fixture.single_node_example()))
    g.cluster = fixture.start_cluster('single_node', cfg)
    g.solo = g.cluster.solo
    g.caller = fixture.connect(g.solo, CALLER, CALLER_PASSWORD)
end)

g.after_all(function()
    if g.caller ~= nil then
        pcall(g.caller.close, g.caller)
        g.caller = nil
    end
    fixture.stop_cluster(g.cluster)
    g.cluster, g.solo = nil, nil
end)

-- The restart group boots the documented block as it stands and kills the
-- instance with kill(9) rather than stopping it: a clean handover would
-- stand in for the abrupt loss these durability pins are about.
gr.before_all(function()
    local cfg = fixture.add_harness_superuser(table.deepcopy(fixture.single_node_example()))
    gr.cluster = fixture.start_cluster('single_node_restart', cfg)
    gr.solo = gr.cluster.solo
end)

gr.after_all(function()
    fixture.stop_cluster(gr.cluster)
    gr.cluster, gr.solo = nil, nil
end)

-- test_the_lock_table_survives_an_abrupt_restart checks that a node killed
-- without a shutdown comes back serving the leases it stored, with token
-- fencing intact.
function gr.test_the_lock_table_survives_an_abrupt_restart()
    local cn = fixture.connect(gr.solo, CALLER, CALLER_PASSWORD)
    cn:call(ACQUIRE, {'solo-carry', 3600, {token = 'PT'}})
    cn:close()

    gr.solo.process:kill(9)
    gr.solo:start()
    fixture.wait_until(function()
        return gr.solo:eval([[
            return box.info.ro == false
                and box.info.election.state == 'leader'
                and box.info.synchro.queue.owner == box.info.id
        ]])
    end, 'the restarted instance to lead and own the queue again')

    local back = fixture.connect(gr.solo, CALLER, CALLER_PASSWORD)
    t.assert_equals(fixture.acquire_verdict(back, 'solo-carry', TTL, {token = 'foreign'}),
                    errors.IN_USE.type, 'the restarted node still holds the lease it stored')
    t.assert_equals(fixture.acquire_verdict(back, 'solo-carry', 3600, {token = 'PT'}), 'PT',
                    'the token carried across the crash still fences after the restart')
    t.assert_equals(fixture.release_verdict(back, 'solo-carry', 'PT'), 'released',
                    'and releases there')
    back:close()
end

-- The negative control for the documented block: the same config with the
-- failover declaration removed. The instance it brings up is writable and
-- registers the surface like the documented one, but it owns no
-- synchronous-transaction queue, so what pins a lock write on the documented
-- example is the election declaration and not the instance count.
gn.before_all(function()
    local cfg = fixture.add_harness_superuser(table.deepcopy(fixture.single_node_example()))
    cfg.replication.failover = nil
    gn.cluster = fixture.start_cluster('single_node_no_election', cfg)
    gn.solo = gn.cluster.solo
end)

gn.after_all(function()
    fixture.stop_cluster(gn.cluster)
    gn.cluster, gn.solo = nil, nil
end)

-- test_the_instance_without_an_election_registers_the_surface checks that the
-- role reaches a writable instance that never holds an election.
function gn.test_the_instance_without_an_election_registers_the_surface()
    t.assert_equals(gn.solo:eval([[
        return box.func['dlm.acquire'] ~= nil and box.func['dlm.release'] ~= nil
    ]]), true, 'the leaderless instance carries the whole wire surface')
end

-- test_a_lock_write_without_an_election_dies_on_the_unclaimed_queue checks
-- that the refusal of a lease write on that instance is the core's queue
-- refusal, so it never reaches the caller as a dlm verdict.
function gn.test_a_lock_write_without_an_election_dies_on_the_unclaimed_queue()
    local cn = fixture.connect(gn.solo, CALLER, CALLER_PASSWORD)
    fixture.call_core_error(cn, ACQUIRE, {'solo-leaderless', TTL, {token = 'T1'}},
                            'ClientError', 227)
    cn:close()
end

-- test_a_refused_lock_write_stores_no_lease checks that the queue refusal
-- leaves no half-written lease behind.
function gn.test_a_refused_lock_write_stores_no_lease()
    local cn = fixture.connect(gn.solo, CALLER, CALLER_PASSWORD)
    fixture.timed_call(cn, ACQUIRE, {'solo-nothing', TTL, {token = 'T1'}})
    cn:close()
    t.assert_equals(fixture.gauge_value(gn.solo, STORED), 0, 'the refused write stored no lease')
end
