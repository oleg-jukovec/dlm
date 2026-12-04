--- The garbage-collection collector of the published surface: what
--- `dlm.collect_expired` does with a row a task hands it, driven inside a
--- booted instance rather than over the wire, because the entry is a hook
--- a task's fiber calls and the wire refuses its name. Every pass these
--- cases run is the documented shape of the pairing: the cutter hands a
--- row over and the collector decides it again in its own transaction, so
--- the readings that follow are the published ones — the metrics catalog
--- and the two stored procedures.
---
--- The suite boots the single-node deployment README documents: it is the
--- cheapest documented cluster that elects a writable instance, and it
--- declares no GC task of its own, so a pass runs only where a case drives
--- one. The task cycle across real conflicts is pinned by the GC pairing
--- suite, which boots the documented pairing block.
local t = require('luatest')

local fixture = require('test.integration.cluster_fixture')
local errors = require('dlm.errors')

local g = t.group('dlm_gc_collector')

local ACQUIRE = 'dlm.acquire'

local CALLER = 'app_user'
local CALLER_PASSWORD = 'secret'

local STORED = 'dlm_locks_stored'

-- TTL is a lease the collector's fresh read must find alive; INERT_TTL is
-- the shortest published ttl, a lease inert a moment after its grant.
local TTL = 30
local INERT_TTL = 1

-- PASS_LIMIT is how long a documented pass is given to cut and collect a
-- row whose lease has died: the scan delay of the documented pairing is
-- one second, so this is room for several passes rather than a wait.
local PASS_LIMIT = 10

g.before_all(function()
    local cfg = fixture.add_harness_superuser(table.deepcopy(fixture.single_node_example()))
    g.cluster = fixture.start_cluster('gc_collector', cfg)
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

-- a_pass runs one collection pass inside the instance the way the
-- documented pairing task does: the cutter hands over each row it cuts and
-- the collector decides it. It hands back the rows the pass handed over.
local function a_pass(srv)
    return srv:eval([[
        local dlm = require('dlm')
        local generator, state, control = dlm.iterate_expired('dlm_locks')
        local handed = 0
        for _, row in generator, state, control do
            handed = handed + 1
            dlm.collect_expired('dlm_locks', {}, row)
        end
        return handed
    ]])
end

-- collect_by_hand runs the collector on one lock name inside the instance,
-- the way a task whose own predicate already judged the row collectable
-- runs it: the name is all the collector reads of a hand-over. The collect
-- travels protected because its raise is an answer these cases assert, and
-- the answer comes back as the published kind pair or its absence.
local function collect_by_hand(srv, name, args)
    return srv:eval([[
        local args, name = ...
        local ok, err = pcall(require('dlm').collect_expired, 'dlm_locks', args, {name})
        if ok then
            return {raised = false}
        end
        -- A published kind is a box error object carrying both halves of
        -- its pair; the core's own answers carry a pair of their own and
        -- a bare Lua error carries none.
        local carries = type(err) == 'cdata' or type(err) == 'table'
        return {raised = true, kind = carries and err.type or nil,
                code = carries and err.code or nil}
    ]], {args or {}, name})
end

-- test_the_collector_collects_the_row_a_pass_handed_over checks that the
-- collector follows the decision it was handed: a row the cutter cut and
-- the fresh read still finds inert leaves the space.
function g.test_the_collector_collects_the_row_a_pass_handed_over()
    local stored = fixture.gauge_value(g.solo, STORED)
    g.caller:call(ACQUIRE, {'gc-hook-inert', INERT_TTL, {token = 'I'}})
    local handed = 0
    fixture.wait_until(function()
        handed = handed + a_pass(g.solo)
        return handed > 0
    end, 'the pass that cuts the inert lease', PASS_LIMIT)

    t.assert_equals(fixture.gauge_value(g.solo, STORED), stored,
                    'the row one pass handed over was collected by that pass')
    t.assert_equals(fixture.release_verdict(g.caller, 'gc-hook-inert', 'I'), errors.NOT_FOUND.type,
                    'the collected lock is answered as gone')
end

-- test_the_collector_keeps_a_lease_its_fresh_read_finds_alive checks that a
-- predicate judging a live lease collectable does not collect it, because
-- the decision the collector acts on is the one its own read takes.
function g.test_the_collector_keeps_a_lease_its_fresh_read_finds_alive()
    local stored = fixture.gauge_value(g.solo, STORED)
    g.caller:call(ACQUIRE, {'gc-hook-alive', TTL, {token = 'A'}})
    collect_by_hand(g.solo, 'gc-hook-alive', {})

    t.assert_equals(fixture.gauge_value(g.solo, STORED), stored + 1,
                    'the live lease survived a hand-over its predicate judged collectable')
    t.assert_equals(fixture.release_verdict(g.caller, 'gc-hook-alive', 'A'), 'released',
                    'and its token still fences it')
end

-- test_the_collector_answers_an_unheld_name_without_raising checks that a
-- hand-over for a name no token holds is a decided case rather than an
-- error: the row it was to collect is not there, and the pass moves on.
function g.test_the_collector_answers_an_unheld_name_without_raising()
    local stored = fixture.gauge_value(g.solo, STORED)
    local answer = collect_by_hand(g.solo, 'gc-hook-unheld', {})

    t.assert_equals(answer.raised, false, 'an absent row is answered without a raise')
    t.assert_equals(fixture.gauge_value(g.solo, STORED), stored, 'nothing left the space')
end

-- test_the_collector_ignores_the_expiry_field_the_task_args_name checks
-- that the task's args configure its predicate and not this entry: args
-- pointing at `acquired_at` judge a fresh lease collectable, and the
-- collector still decides from `expires_at` and spares it.
function g.test_the_collector_ignores_the_expiry_field_the_task_args_name()
    g.caller:call(ACQUIRE, {'gc-hook-args', TTL, {token = 'G'}})
    collect_by_hand(g.solo, 'gc-hook-args',
                    {time_create_field = 'acquired_at', lifetime_in_seconds = 0})

    t.assert_equals(fixture.release_verdict(g.caller, 'gc-hook-args', 'G'), 'released',
                    'the collector decides from dlm own expiry field alone')
end

-- test_the_collector_refuses_a_hand_over_carrying_no_name checks that a
-- hand-over with no lock name is refused as an argument before any storage
-- is touched, on a booted instance as much as in the unit suite.
function g.test_the_collector_refuses_a_hand_over_carrying_no_name()
    local stored = fixture.gauge_value(g.solo, STORED)
    local answer = collect_by_hand(g.solo, nil, {})

    t.assert_equals(answer.raised, true, 'a hand-over carrying nothing is refused')
    t.assert_equals({answer.kind, answer.code}, {errors.ILLEGAL_PARAMS.type, errors.ILLEGAL_PARAMS.code},
                    'the refusal is the published argument kind on a booted instance too')
    t.assert_equals(fixture.gauge_value(g.solo, STORED), stored, 'the refusal touched no lock')
end

-- test_the_collector_reports_a_space_the_instance_has_no_longer checks that
-- a collect with no space to read is reported rather than contained: the
-- conflict the hook absorbs is a racing write, and every other failure
-- stays the task's to hear, the way the pairing suite pins that a task
-- survives hearing it.
function g.test_the_collector_reports_a_space_the_instance_has_no_longer()
    g.solo:eval('require("dlm").free()')
    local answer = collect_by_hand(g.solo, 'gc-hook-freed', {})
    local verdict = fixture.acquire_verdict(g.caller, 'gc-hook-freed', TTL, {token = 'F'})
    g.solo:eval('require("dlm").init()')

    t.assert(answer.raised, 'a collect with no space to read raises')
    t.assert_equals(verdict, errors.NOT_INITIALIZED.type, 'and the space really is the answer')
end
