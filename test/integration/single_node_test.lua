-- Integration tests for the single-node deployment README.md documents:
-- a lone instance with an election is a full dlm deployment. The fixture
-- parses the documented fenced YAML example out of README.md, so the
-- suite goes red when the documented configuration stops working.
-- Instance state is read through the admin console, never through the
-- module under test.
local t = require('luatest')
local fiber = require('fiber')

local fixture = require('test.integration.cluster_fixture')
local errors = require('dlm.errors')

local g = t.group('dlm_single_node')

local ACQUIRE = 'dlm.acquire'
local RELEASE = 'dlm.release'
local TTL = 30

-- BLIND_ROUNDS is how many immediate-acquire races one round-robin test
-- drives: enough that a lost race ending in anything but IN_USE shows up,
-- few enough to stay cheap.
local BLIND_ROUNDS = 10

-- CALLER is the EXECUTE-granted account the documented example declares,
-- and every lock CALL here runs as it. The example names no superuser,
-- while the suite reads instance state through eval, so the fixture
-- appends luatest's own superuser and changes nothing else.
local CALLER = 'app_user'
local CALLER_PASSWORD = 'secret'

-- waiter parks the CALL in its own fiber on its own connection: a waiting
-- CALL blocks, and the test's fiber must stay free to release.
local function waiter(srv, args)
    local cn = fixture.connect(srv, CALLER, CALLER_PASSWORD)
    local f = fiber.new(function()
        return fixture.timed_call(cn, ACQUIRE, args)
    end)
    f:set_joinable(true)
    return {
        cn = cn,
        join = function()
            local _, out = f:join()
            return out
        end,
    }
end

-- answered describes what one acquire CALL handed back, so a race that
-- goes wrong says so instead of only failing a counter.
local function answered(out)
    if out.ok then
        return ('granted %s'):format(out.res.token)
    end
    return ('%s/%s: %s'):format(tostring(out.res.type), tostring(out.res.code),
                                tostring(out.res.message))
end

g.before_all(function()
    g.example = fixture.single_node_example()
end)

g.before_each(function()
    local cfg = fixture.add_harness_superuser(table.deepcopy(g.example))
    g.cluster = fixture.start_cluster('single_node', cfg)
    g.solo = g.cluster.solo
    g.caller = fixture.connect(g.solo, CALLER, CALLER_PASSWORD)
end)

g.after_each(function()
    if g.caller ~= nil then
        pcall(g.caller.close, g.caller)
        g.caller = nil
    end
    fixture.stop_cluster(g.cluster)
    g.cluster, g.solo = nil, nil
end)

-- test_the_example_boots_elected checks that the documented example
-- brings up an elected leader that owns the synchronous-transaction
-- queue, has the MVCC engine on and the full dlm surface, and that the
-- role registered exactly once.
function g.test_the_example_boots_elected()
    t.assert_equals(g.solo:eval('return 1 + 1'), 2,
                    'the instance answers eval')
    t.assert_equals(g.solo:eval('return box.info.ro'), false,
                    'the elected instance is not read-only')
    t.assert_equals(g.solo:eval('return box.info.election.state'), 'leader')
    t.assert_equals(g.solo:eval([[
        return box.info.synchro.queue.owner == box.info.id
    ]]), true, 'the instance owns the synchronous transaction queue')
    -- box.cfg.use_mvcc_engine reads NULL on a config-booted instance, so
    -- the legacy accessor is the one that shows the example's pin.
    t.assert_equals(g.solo:eval('return box.cfg.memtx_use_mvcc_engine'), true,
                    'the example enables the MVCC engine')
    t.assert_equals(g.solo:eval([[
        return box.space.dlm_locks ~= nil
            and box.func['dlm.acquire'] ~= nil
            and box.func['dlm.release'] ~= nil
    ]]), true, 'the space and both stored functions exist')
    t.assert_equals(fixture.registration_passes(g.solo), 1,
                    'the role must register exactly once at boot')
end

-- test_lock_cycle_on_one_instance walks one lock through acquire,
-- conflict, refresh, release, double release and expiry takeover over
-- the wire as the example's granted user.
function g.test_lock_cycle_on_one_instance()
    local taken = g.caller:call(ACQUIRE, {'cycle', TTL})
    t.assert_equals(#taken.token, 36, 'a fresh acquire mints a uuid token')

    fixture.call_error(g.caller, ACQUIRE, {'cycle', TTL, {token = 'intruder'}},
                       errors.IN_USE.type, errors.IN_USE.code)

    local refreshed = g.caller:call(ACQUIRE, {'cycle', TTL, {token = taken.token}})
    t.assert_equals(refreshed.token, taken.token,
                    'the same token refreshes and converges')

    t.assert(g.caller:call(RELEASE, {'cycle', taken.token}) == nil,
             'release returns NULL')
    fixture.call_error(g.caller, RELEASE, {'cycle', taken.token},
                       errors.NOT_FOUND.type, errors.NOT_FOUND.code)

    local first = g.caller:call(ACQUIRE, {'expiring', 1})
    fiber.sleep(3)
    local second = g.caller:call(ACQUIRE, {'expiring', TTL})
    t.assert_equals(#second.token, 36)
    t.assert(second.token ~= first.token,
             'the takeover of an expired lease mints a fresh token')
    g.caller:call(RELEASE, {'expiring', second.token})
end

-- test_exclusivity_holds_under_a_waiter_race parks two waiting acquirers
-- on a held lock, lets the holder go, and demands exactly one grant: the
-- MVCC engine the example enables must keep the read-confirmed decision
-- honest, and the loser is answered inside the published error tables.
function g.test_exclusivity_holds_under_a_waiter_race()
    g.caller:call(ACQUIRE, {'race', TTL, {token = 'H'}})

    local waiting = {}
    for _, token in ipairs({'W1', 'W2'}) do
        waiting[#waiting + 1] = waiter(g.solo,
                                       {'race', TTL, {token = token, timeout = 5}})
    end
    fiber.sleep(0.5)
    g.caller:call(RELEASE, {'race', 'H'})

    local outs = {}
    for _, w in ipairs(waiting) do
        outs[#outs + 1] = w.join()
        w.cn:close()
    end
    local granted, refused = {}, {}
    for _, out in ipairs(outs) do
        if out.ok then
            granted[#granted + 1] = out
        else
            refused[#refused + 1] = out
        end
    end
    local detail = ('the waiter race answered %s and %s')
                       :format(answered(outs[1]), answered(outs[2]))
    t.assert_equals(#granted, 1, ('%s: exactly one waiter may take the lock'):format(detail))
    t.assert_equals(#refused, 1, ('%s: the other waiter must lose'):format(detail))
    fixture.assert_wire_error(refused[1].res, errors.IN_USE.type, errors.IN_USE.code)
    t.assert(refused[1].elapsed >= 5 and refused[1].elapsed <= 7,
             ('the loser is answered at its own deadline, waited %.3f s')
                 :format(refused[1].elapsed))

    local rows = g.solo:eval([[
        local out = {}
        for _, row in box.space.dlm_locks:pairs() do
            if row[1] == 'race' then
                out[#out + 1] = row[2]
            end
        end
        return out
    ]])
    t.assert_equals(rows, {granted[1].res.token},
                    'exactly one row names the granted token')
    g.caller:call(RELEASE, {'race', granted[1].res.token})
end

-- test_one_immediate_acquirer_loses_a_blind_race runs acquires that ask
-- for no patience against one another over fresh lock names, round after
-- round: exactly one CALL is granted and the other reports IN_USE, and no
-- round ends in anything outside the published error tables.
function g.test_one_immediate_acquirer_loses_a_blind_race()
    for round = 1, BLIND_ROUNDS do
        local name = ('blind-%d'):format(round)
        local first, second = fixture.connect(g.solo, CALLER, CALLER_PASSWORD),
                              fixture.connect(g.solo, CALLER, CALLER_PASSWORD)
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

        local detail = ('round %d answered %s and %s')
                           :format(round, answered(out1), answered(out2))
        local granted, refused = {}, {}
        for _, out in ipairs({out1, out2}) do
            if out.ok then
                granted[#granted + 1] = out
            else
                refused[#refused + 1] = out
            end
        end
        t.assert_equals(#granted, 1, ('%s: exactly one CALL may grant'):format(detail))
        t.assert_equals(#refused, 1, ('%s: exactly one CALL may fail'):format(detail))
        fixture.assert_wire_error(refused[1].res, errors.IN_USE.type, errors.IN_USE.code)
        g.caller:call(RELEASE, {name, granted[1].res.token})
    end
end

-- test_lock_table_survives_an_abrupt_restart kills the solo instance with
-- a held lock and starts it again in the same directory: the lock table
-- comes back from the WAL and snapshot, and token fencing keeps working
-- across the restart.
function g.test_lock_table_survives_an_abrupt_restart()
    g.caller:call(ACQUIRE, {'carry', 3600, {token = 'PT'}})
    pcall(g.caller.close, g.caller)
    g.caller = nil

    g.solo.process:kill(9)
    g.solo:start()
    -- A restarted solo rejoins the election and stays a follower for a
    -- short window before it can serve an is_sync write again.
    fixture.wait_until(function()
        return g.solo:eval([[
            return box.info.ro == false
                and box.info.election.state == 'leader'
                and box.info.synchro.queue.owner == box.info.id
        ]])
    end, 'the restarted instance to lead and own the queue again')

    local cn = fixture.connect(g.solo, CALLER, CALLER_PASSWORD)
    fixture.call_error(cn, ACQUIRE, {'carry', TTL, {token = 'foreign'}},
                       errors.IN_USE.type, errors.IN_USE.code)
    local refreshed = cn:call(ACQUIRE, {'carry', 3600, {token = 'PT'}})
    t.assert_equals(refreshed.token, 'PT',
                    'the holder refreshes on the same token after the restart')
    t.assert(cn:call(RELEASE, {'carry', 'PT'}) == nil,
             'release works after the restart')
    cn:close()
end
