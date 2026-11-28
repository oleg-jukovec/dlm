-- Integration tests for the replicaset deployment README.md documents:
-- three instances of one replicaset, one replicated lock table writable
-- on exactly one of them. The fixture parses the documented example out
-- of README.md and the suites boot it verbatim, so these tests go red
-- when the documented deployment stops working. Instance state is read
-- through the admin console, never through the module under test; every
-- lock CALL runs as the example's EXECUTE-granted user.
local t = require('luatest')

local fixture = require('test.integration.cluster_fixture')

local g = t.group('dlm_replicaset')
local gf = t.group('dlm_replicaset_failover')

local ACQUIRE = 'dlm.acquire'
local RELEASE = 'dlm.release'
local TTL = 30

-- CALLER is the EXECUTE-granted account the documented example declares,
-- and every lock CALL here runs as it. The example names no superuser,
-- while the suites read instance state through eval, so the fixture
-- appends luatest's own superuser and changes nothing else.
local CALLER = 'app_user'
local CALLER_PASSWORD = 'secret'

-- DEFERRAL_LINE is the message the role logs when apply() finds the
-- instance read-only: the surface arrives by replication instead.
local DEFERRAL_LINE = 'schema and functions come by replication'

-- The failover pins run on the example's election and synchro defaults,
-- so promotion and the loss of a majority are given generous windows.
local PROMOTION_TIMEOUT = 30

-- instance_names lists the instance names a decoded example declares,
-- sorted, so a suite can name the topology it booted.
local function instance_names(example)
    local names = {}
    for _, group in pairs(example.groups) do
        for _, replicaset in pairs(group.replicasets) do
            for name in pairs(replicaset.instances) do
                names[#names + 1] = name
            end
        end
    end
    table.sort(names)
    return names
end

-- ro_answer hands back box.info.ro as a text verdict, so a pin states
-- the exact signal it expects ('true', 'false') rather than a bare value
-- a log line or a missing flag could also satisfy.
local function ro_answer(srv)
    return tostring(srv:eval('return box.info.ro'))
end

-- leader_name answers which instance claims the RAFT leadership, nil if
-- none does.
local function leader_name(srv)
    if srv:eval('return box.info.election.state') == 'leader' then
        return srv.alias
    end
end

-- find_rw waits for exactly one writable, elected instance among the
-- servers handed in and returns it.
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

local function row_present(srv, name)
    return srv:eval('return box.space.dlm_locks:get(...) ~= nil', {name})
end

local function followers_of(servers, rw)
    local followers = {}
    for _, srv in ipairs(servers) do
        if srv ~= rw then
            followers[#followers + 1] = srv
        end
    end
    return followers
end

g.before_all(function()
    g.example = fixture.replicaset_example()
    local cfg = fixture.add_harness_superuser(table.deepcopy(g.example))
    g.cluster = fixture.start_cluster('replicaset', cfg)
    g.servers = {g.cluster['dlm-1'], g.cluster['dlm-2'], g.cluster['dlm-3']}
    g.rw = find_rw(g.servers)
    g.followers = followers_of(g.servers, g.rw)
    g.caller = fixture.connect(g.rw, CALLER, CALLER_PASSWORD)
end)

g.after_all(function()
    if g.caller ~= nil then
        pcall(g.caller.close, g.caller)
        g.caller = nil
    end
    fixture.stop_cluster(g.cluster)
    g.cluster, g.rw, g.followers = nil, nil, nil
end)

-- test_the_example_boots_one_elected_master checks that the documented
-- example brings up exactly one elected RW master owning the
-- synchronous-transaction queue, two followers, the MVCC engine and the
-- full dlm surface on all three instances, with the role registering on
-- the master alone and deferring on each follower.
function g.test_the_example_boots_one_elected_master()
    t.assert_equals(instance_names(g.example), {'dlm-1', 'dlm-2', 'dlm-3'},
                    'the example declares three named instances')

    local leaders = {}
    for _, srv in ipairs(g.servers) do
        local leader = leader_name(srv)
        if leader ~= nil then
            leaders[#leaders + 1] = leader
        end
        t.assert_equals(ro_answer(srv), srv == g.rw and 'false' or 'true',
                        ('%s: only the elected master is writable'):format(srv.alias))
        t.assert_equals(srv:eval('return box.info.election.state'),
                        srv == g.rw and 'leader' or 'follower',
                        ('%s: the election names the master a leader and the rest followers')
                            :format(srv.alias))
    end
    t.assert_equals(leaders, {g.rw.alias}, 'exactly one instance claims the leadership')
    t.assert_equals(g.rw:eval([[
        return box.info.synchro.queue.owner == box.info.id
    ]]), true, 'the elected master owns the synchronous transaction queue')

    for _, srv in ipairs(g.servers) do
        t.assert_equals(srv:eval('return box.cfg.memtx_use_mvcc_engine'), true,
                        ('%s: the example enables the MVCC engine'):format(srv.alias))
        t.assert_equals(srv:eval([[
            return box.space.dlm_locks ~= nil
                and box.func['dlm.acquire'] ~= nil
                and box.func['dlm.release'] ~= nil
        ]]), true, ('%s: the space and both stored functions exist'):format(srv.alias))
    end

    t.assert_equals(fixture.registration_passes(g.rw), 1,
                    'the role must register exactly once on the elected master')
    for _, srv in ipairs(g.followers) do
        t.assert_equals(fixture.registration_passes(srv), 0,
                        ('%s: a follower must never register'):format(srv.alias))
        t.assert(srv:grep_log(DEFERRAL_LINE, math.huge) ~= nil,
                 ('%s: the follower must log the replication deferral'):format(srv.alias))
    end
    t.assert_equals(g.rw:grep_log(DEFERRAL_LINE, math.huge), nil,
                    'the elected master must not take the deferral path')
end

-- test_lock_state_is_replicated_and_locked_to_one_writer checks that a
-- lock written on the master reaches both followers' copies and that the
-- followers read the same held state the master answers: a foreign
-- acquire is IN_USE, and the row is gone from every copy once the
-- master's release lands.
function g.test_lock_state_is_replicated_and_locked_to_one_writer()
    local taken = g.caller:call(ACQUIRE, {'rs-replicated', TTL, {token = 'H'}})
    t.assert_equals(taken.token, 'H')
    fixture.call_error(g.caller, ACQUIRE, {'rs-replicated', TTL, {token = 'intruder'}},
                       'IN_USE', 2)

    for _, srv in ipairs(g.followers) do
        fixture.wait_until(function()
            return row_present(srv, 'rs-replicated')
        end, ('the held row to reach %s'):format(srv.alias))
    end

    t.assert(g.caller:call(RELEASE, {'rs-replicated', 'H'}) == nil,
             'release returns NULL on the master')
    for _, srv in ipairs(g.followers) do
        fixture.wait_until(function()
            return not row_present(srv, 'rs-replicated')
        end, ('the released row to disappear from %s'):format(srv.alias))
    end
end

-- test_a_follower_answers_reads_and_refuses_writes checks the split a
-- follower answers with: every read-path outcome comes from its own
-- replicated copy, every write path dies on the core read-only error at
-- once, and a wait never turns such a refusal into IN_USE. The master
-- answers the same CALLs as before the probes.
function g.test_a_follower_answers_reads_and_refuses_writes()
    local follower = g.followers[1]
    fixture.wait_until(function()
        return row_present(follower, 'rs-held') == false
            and not row_present(follower, 'rs-absent')
    end, "the followers' copies to be clear of the probe names")
    g.caller:call(ACQUIRE, {'rs-held', TTL, {token = 'H'}})

    local cn = fixture.connect(follower, CALLER, CALLER_PASSWORD)
    fixture.call_error(cn, ACQUIRE, {'rs-held', TTL, {token = 'intruder'}}, 'IN_USE', 2)

    local out = fixture.timed_call(cn, ACQUIRE, {'rs-held', TTL, {token = 'W', timeout = 2}})
    t.assert(not out.ok, 'a waiting acquire of a held lock must not be granted on a follower')
    fixture.assert_wire_error(out.res, 'IN_USE', 2)
    t.assert(out.elapsed >= 2 and out.elapsed <= 4,
             ('the wait runs to the caller deadline on the replica copy, waited %.3f s')
                 :format(out.elapsed))

    fixture.call_error(cn, RELEASE, {'rs-held', 'intruder'}, 'STALE_TOKEN', 4)

    local err = fixture.call_error(cn, RELEASE, {'rs-held', 'H'}, 'ClientError', 7)
    t.assert(err.message:find('read%-only instance') ~= nil,
             ('the core read-only error is expected, got: %s'):format(err.message))

    out = fixture.timed_call(cn, ACQUIRE, {'rs-free', TTL, {token = 'W', timeout = 3}})
    t.assert(not out.ok, 'a waiting acquire of a free name must not be granted on a follower')
    fixture.assert_wire_error(out.res, 'ClientError', 7)
    t.assert(out.elapsed < 1,
             ('patience never turns a follower write into a wait, waited %.3f s')
                 :format(out.elapsed))

    fixture.call_error(cn, RELEASE, {'rs-absent', 'H'}, 'NOT_FOUND', 3)
    cn:close()

    fixture.call_error(g.caller, ACQUIRE, {'rs-held', TTL, {token = 'intruder'}}, 'IN_USE', 2)
    fixture.call_error(g.caller, RELEASE, {'rs-held', 'intruder'}, 'STALE_TOKEN', 4)
    t.assert(g.caller:call(RELEASE, {'rs-held', 'H'}) == nil,
             'the master still answers its holder')
    t.assert_equals(g.rw:eval('return box.space.dlm_locks:len()'), 0,
                    'the follower probes left no row anywhere')
end

gf.before_all(function()
    local cfg = fixture.add_harness_superuser(table.deepcopy(fixture.replicaset_example()))
    gf.cluster = fixture.start_cluster('replicaset_failover', cfg)
    gf.servers = {gf.cluster['dlm-1'], gf.cluster['dlm-2'], gf.cluster['dlm-3']}
end)

gf.after_all(function()
    fixture.stop_cluster(gf.cluster)
    gf.cluster, gf.servers = nil, nil
end)

-- test_losing_one_of_three_moves_the_writer checks the durability the
-- three-instance example promises: after a SIGKILL of the RW master the
-- surviving pair is a quorum, one of them is elected and writes locks
-- again without registering anything, and the pre-crash token still
-- fences the carried lock there. After a second kill no majority is
-- left: the last instance is read-only, and only read-path answers work.
function gf.test_losing_one_of_three_moves_the_writer()
    local rw = find_rw(gf.servers)
    local standby = followers_of(gf.servers, rw)

    local cn = fixture.connect(rw, CALLER, CALLER_PASSWORD)
    cn:call(ACQUIRE, {'rs-carry', 3600, {token = 'PT'}})
    pcall(cn.close, cn)

    fixture.wait_until(function()
        return row_present(standby[1], 'rs-carry') and row_present(standby[2], 'rs-carry')
    end, 'the carried row to reach both standbys')

    local passes_at_boot = {}
    for _, srv in ipairs(gf.servers) do
        passes_at_boot[srv.alias] = fixture.registration_passes(srv)
    end

    rw.process:kill(9)

    local survivors = followers_of(gf.servers, rw)
    local promoted = find_rw(survivors, PROMOTION_TIMEOUT)
    local last = followers_of(survivors, promoted)[1]
    t.assert_equals(ro_answer(last), 'true',
                    ('%s: the non-elected survivor stays read-only'):format(last.alias))
    t.assert_equals(promoted:eval('return box.info.election.state'), 'leader',
                    ('%s: the promoted survivor is the elected leader'):format(promoted.alias))
    t.assert_equals(promoted:eval([[
        return box.info.synchro.queue.owner == box.info.id
    ]]), true, ('%s: the promoted survivor owns the synchronous transaction queue')
                      :format(promoted.alias))

    t.assert_equals(fixture.registration_passes(promoted), passes_at_boot[promoted.alias],
                    'the promoted instance must not register anything again')
    t.assert_equals(fixture.count_log_lines(promoted, 'Error applying role'), 0,
                    'the promoted instance must not have a failed registration either')
    t.assert(promoted:grep_log(DEFERRAL_LINE, math.huge) ~= nil,
             'the promoted instance deferred its registration at boot')

    local cn2 = fixture.connect(promoted, CALLER, CALLER_PASSWORD)
    local refreshed = cn2:call(ACQUIRE, {'rs-carry', 3600, {token = 'PT'}})
    t.assert_equals(refreshed.token, 'PT',
                    'the pre-crash token still fences the carried lock on the new master')
    fixture.call_error(cn2, ACQUIRE, {'rs-carry', 3600, {token = 'intruder'}}, 'IN_USE', 2)
    local fresh = cn2:call(ACQUIRE, {'rs-after-failover', TTL})
    t.assert_equals(#fresh.token, 36,
                    'a fresh is_sync write completes on the promoted instance with two of three alive')
    t.assert(cn2:call(RELEASE, {'rs-after-failover', fresh.token}) == nil,
             'the new master answers its own release')
    cn2:close()

    promoted.process:kill(9)
    fixture.wait_until(function()
        return ro_answer(last) == 'true'
            and last:eval('return box.info.election.state') == 'follower'
    end, 'the last instance to lose its leadership', PROMOTION_TIMEOUT)

    local cn3 = fixture.connect(last, CALLER, CALLER_PASSWORD)
    local err = fixture.call_error(cn3, ACQUIRE, {'rs-quorum-lost', TTL, {token = 'T'}},
                                   'ClientError', 7)
    t.assert(err.message:find('read%-only instance') ~= nil,
             ('below a majority a write must die on the read-only error, got: %s')
                 :format(err.message))
    fixture.call_error(cn3, ACQUIRE, {'rs-carry', TTL, {token = 'intruder'}}, 'IN_USE', 2)
    fixture.call_error(cn3, RELEASE, {'rs-absent', 'H'}, 'NOT_FOUND', 3)
    cn3:close()
end
