--- The replicaset deployment README.md documents: one storage group, three
--- instances of it, the lock table replicated and writable on exactly one
--- at a time. Lock state is read only through the published answers that
--- exist for it: the fencing verdicts of `acquire` and `release`, and the
--- `dlm_locks_stored` gauge.
local t = require('luatest')

local fixture = require('test.integration.cluster_fixture')
local errors = require('dlm.errors')

local g = t.group('dlm_replicaset')
local gf = t.group('dlm_replicaset_failover')

local ACQUIRE = 'dlm.acquire'
local RELEASE = 'dlm.release'
local STORED = 'dlm_locks_stored'
local TTL = 30

-- CALLER is the EXECUTE-granted account the documented example declares,
-- and every lock CALL here runs as it. The example names no superuser,
-- while the suites read deployment facts off the instances, so the fixture
-- appends luatest's own superuser and changes nothing else.
local CALLER = 'app_user'
local CALLER_PASSWORD = 'secret'

-- ELECTION_WINDOW bounds a promotion the example's own election settings
-- drive; the suites add no tuning to a documented block.
local ELECTION_WINDOW = 30

-- WAIT_PATIENCE is the patience a CALL is asked to wait with and
-- ANSWERED_AT_ONCE bounds the refusal that never waits, so a patience well
-- above the bound is what the case measures rather than a pair of literals
-- that have to be kept in step by hand.
local WAIT_PATIENCE = 3
local ANSWERED_AT_ONCE = 0.5

-- declared_instances lists the instance names a decoded example declares,
-- sorted, so a case can name the topology it booted.
local function declared_instances(example)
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

-- declared_roles lists the role each instance of a decoded example enables,
-- in the order the instance names sort.
local function declared_roles(example)
    local names = declared_instances(example)
    local roles = {}
    for _, name in ipairs(names) do
        for _, group in pairs(example.groups) do
            for _, replicaset in pairs(group.replicasets) do
                local slot = (replicaset.instances or {})[name]
                if slot ~= nil then
                    roles[#roles + 1] = table.concat(slot.roles or {}, ' ')
                end
            end
        end
    end
    return roles
end

-- test_the_example_declares_three_instances_of_one_replicaset checks that
-- the block this suite boots is the one README documents, with its own port
-- range, and not a variant another suite owns.
function g.test_the_example_declares_three_instances_of_one_replicaset()
    t.assert_equals(declared_instances(g.example), {'dlm-1', 'dlm-2', 'dlm-3'},
                    'the example declares three named instances')
    t.assert_equals(declared_roles(g.example), {'roles.dlm', 'roles.dlm', 'roles.dlm'},
                    'every instance of the example enables the role')
    t.assert_equals(g.example.replication.failover, 'election',
                    'the example leaves the write to the election')
end

-- test_the_example_elects_exactly_one_writable_instance checks that exactly
-- one instance of the documented example answers writable and the other two
-- do not, the deployment fact the lock writes rest on.
function g.test_the_example_elects_exactly_one_writable_instance()
    local writable, count = {}, 0
    for _, srv in ipairs(g.servers) do
        if fixture.ro_answer(srv) == 'false' then
            writable[#writable + 1] = srv.alias
            count = count + 1
        end
    end
    t.assert_equals(count, 1, 'exactly one instance of three is writable')
    t.assert_equals(writable[1], g.rw.alias, 'and it is the one the suite found')
end

-- test_the_elected_instance_owns_the_synchronous_queue checks that the
-- writable instance has claimed the synchronous-transaction queue an is_sync
-- lock write needs.
function g.test_the_elected_instance_owns_the_synchronous_queue()
    t.assert_equals(g.rw:eval('return box.info.synchro.queue.owner == box.info.id'), true,
                    'the elected instance owns the synchronous transaction queue')
end

-- test_the_example_enables_the_mvcc_engine checks that every instance of the
-- documented block runs the MVCC engine the block turns on. box.cfg reads
-- NULL for the modern accessor on a config-booted instance, so the legacy
-- name is the one that shows the example's pin.
function g.test_the_example_enables_the_mvcc_engine()
    local off = {}
    for _, srv in ipairs(g.servers) do
        if srv:eval('return box.cfg.memtx_use_mvcc_engine') ~= true then
            off[#off + 1] = srv.alias
        end
    end
    t.assert_equals(off, {}, 'every instance of the example runs the MVCC engine')
end

-- test_the_master_answers_a_call_with_a_grant checks that the role registered
-- the surface on the elected instance of the documented deployment.
function g.test_the_master_answers_a_call_with_a_grant()
    t.assert_equals(fixture.acquire_verdict(g.caller, 'rs-surface', TTL, {token = 'T1'}), 'T1',
                    'a CALL the example grants is served by the elected instance')
    fixture.release_verdict(g.caller, 'rs-surface', 'T1')
end

-- test_a_follower_answers_the_same_call_with_the_core_read_only_refusal
-- checks that the follower holds the procedure too, registered by its own
-- role pass rather than only by replication: the CALL reaches the write path
-- and dies on the core refusal rather than on a missing name.
function g.test_a_follower_answers_the_same_call_with_the_core_read_only_refusal()
    local cn = fixture.connect(g.followers[1], CALLER, CALLER_PASSWORD)
    fixture.call_core_error(cn, ACQUIRE, {'rs-surface', TTL, {token = 'T1'}}, 'ClientError', 7)
    cn:close()
end

-- test_a_held_lock_reaches_every_follower_copy checks that a lock the master
-- stored reaches both follower copies, read through the gauge each instance
-- samples from its own copy.
function g.test_a_held_lock_reaches_every_follower_copy()
    g.caller:call(ACQUIRE, {'rs-replicated', TTL, {token = 'H'}})
    for _, follower in ipairs(g.followers) do
        fixture.wait_until(function()
            return fixture.gauge_value(follower, STORED) == 1
        end, ('the held lock to reach %s'):format(follower.alias))
    end
    local counts = {}
    for _, follower in ipairs(g.followers) do
        counts[follower.alias] = fixture.gauge_value(follower, STORED)
    end
    t.assert_equals(counts, {[g.followers[1].alias] = 1, [g.followers[2].alias] = 1},
                    'both follower copies hold the lock the master stored')
    fixture.release_verdict(g.caller, 'rs-replicated', 'H')
    for _, follower in ipairs(g.followers) do
        fixture.wait_until(function()
            return fixture.gauge_value(follower, STORED) == 0
        end, ('the released lock to leave %s'):format(follower.alias))
    end
end

-- test_a_follower_answers_a_replicated_hold_with_the_conflict checks that a
-- follower reads the state it replicated and answers the published conflict
-- for it, rather than reporting a name it cannot see.
function g.test_a_follower_answers_a_replicated_hold_with_the_conflict()
    g.caller:call(ACQUIRE, {'rs-read', TTL, {token = 'H'}})
    local cn = fixture.connect(g.followers[1], CALLER, CALLER_PASSWORD)
    fixture.wait_until(function()
        return fixture.acquire_verdict(cn, 'rs-read', TTL, {token = 'x'}) == errors.IN_USE.type
    end, ('the held lease to reach %s'):format(g.followers[1].alias))

    t.assert_equals(fixture.acquire_verdict(cn, 'rs-read', TTL, {token = 'x'}),
                    errors.IN_USE.type, 'the follower answers the conflict from its own copy')
    t.assert_equals(fixture.release_verdict(cn, 'rs-read', 'wrong'), errors.STALE_TOKEN.type,
                    'and it answers the fencing verdict of the lease it replicated')
    cn:close()
    fixture.release_verdict(g.caller, 'rs-read', 'H')
end

-- test_a_follower_refuses_a_release_of_the_lease_it_can_read checks that the
-- lease a follower holds in its copy is not its own to delete and that the
-- refusal is the core's.
function g.test_a_follower_refuses_a_release_of_the_lease_it_can_read()
    g.caller:call(ACQUIRE, {'rs-fenced', TTL, {token = 'H'}})
    local cn = fixture.connect(g.followers[1], CALLER, CALLER_PASSWORD)
    fixture.wait_until(function()
        return fixture.release_verdict(cn, 'rs-fenced', 'wrong') == errors.STALE_TOKEN.type
    end, ('the held lease to reach %s'):format(g.followers[1].alias))

    fixture.call_core_error(cn, RELEASE, {'rs-fenced', 'H'}, 'ClientError', 7)
    cn:close()
    t.assert_equals(fixture.release_verdict(g.caller, 'rs-fenced', 'H'), 'released',
                    'the master still answers its holder')
end

-- test_a_follower_never_waits_towards_a_write_it_may_not_make checks that
-- patience never turns a follower write into a wait.
function g.test_a_follower_never_waits_towards_a_write_it_may_not_make()
    local cn = fixture.connect(g.followers[1], CALLER, CALLER_PASSWORD)
    local out = fixture.timed_call(cn, ACQUIRE,
                                   {'rs-patience', TTL, {token = 'W', timeout = WAIT_PATIENCE}})

    t.assert(not out.ok and out.res.type == 'ClientError' and out.res.code == 7,
             'a follower write dies on the core read-only refusal')
    t.assert(out.elapsed < ANSWERED_AT_ONCE,
             ('patience did not turn the refusal into a wait, %.3f s')
                 :format(out.elapsed))
    cn:close()
end

-- test_a_release_reaches_every_follower_copy checks that the delete the
-- master answered travels to both follower copies.
function g.test_a_release_reaches_every_follower_copy()
    g.caller:call(ACQUIRE, {'rs-released', TTL, {token = 'H'}})
    for _, follower in ipairs(g.followers) do
        fixture.wait_until(function()
            return fixture.gauge_value(follower, STORED) == 1
        end, ('the held lock to reach %s'):format(follower.alias))
    end
    g.caller:call(RELEASE, {'rs-released', 'H'})
    for _, follower in ipairs(g.followers) do
        fixture.wait_until(function()
            return fixture.gauge_value(follower, STORED) == 0
        end, ('the released lock to leave %s'):format(follower.alias))
    end
    local counts = {}
    for _, follower in ipairs(g.followers) do
        counts[follower.alias] = fixture.gauge_value(follower, STORED)
    end
    t.assert_equals(counts, {[g.followers[1].alias] = 0, [g.followers[2].alias] = 0},
                    'both follower copies lost the row the master deleted')
end

g.before_all(function()
    g.example = fixture.replicaset_example()
    local cfg = fixture.add_harness_superuser(table.deepcopy(g.example))
    g.cluster = fixture.start_cluster('replicaset', cfg)
    g.servers = {g.cluster['dlm-1'], g.cluster['dlm-2'], g.cluster['dlm-3']}
    g.rw = fixture.find_rw(g.servers)
    g.followers = fixture.followers_of(g.servers, g.rw)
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

-- The failover group boots the documented replicaset with no tuning of its
-- own and waits a failover out on the example's election defaults. A pin of
-- a lost master reads writability off `box.info.ro`: the synchronous-queue
-- owner keeps naming the old owner while an instance is a follower, so it
-- cannot say who is writable. An instance that has to die is killed with
-- kill(9), so a clean leadership handover cannot stand in for the loss.
gf.before_all(function()
    local cfg = fixture.add_harness_superuser(table.deepcopy(fixture.replicaset_example()))
    gf.cluster = fixture.start_cluster('replicaset_failover', cfg)
    gf.servers = {gf.cluster['dlm-1'], gf.cluster['dlm-2'], gf.cluster['dlm-3']}
end)

gf.after_all(function()
    fixture.stop_cluster(gf.cluster)
    gf.cluster, gf.servers, gf.standbys, gf.rw = nil, nil, nil, nil
end)

-- test_the_survivor_fences_the_carried_lease checks that a lease written
-- before the master died is held on the instance the election promotes, under
-- the token it carried.
function gf.test_the_survivor_fences_the_carried_lease()
    local rw = fixture.find_rw(gf.servers)
    gf.standbys = fixture.followers_of(gf.servers, rw)
    local cn = fixture.connect(rw, CALLER, CALLER_PASSWORD)
    cn:call(ACQUIRE, {'rs-carry', 3600, {token = 'PT'}})
    cn:close()
    for _, standby in ipairs(gf.standbys) do
        fixture.wait_until(function()
            return fixture.gauge_value(standby, STORED) == 1
        end, ('the carried lease to reach %s'):format(standby.alias))
    end

    rw.process:kill(9)
    gf.rw = fixture.find_rw(gf.standbys, ELECTION_WINDOW)

    local survivor_cn = fixture.connect(gf.rw, CALLER, CALLER_PASSWORD)
    t.assert_equals(fixture.acquire_verdict(survivor_cn, 'rs-carry', 3600, {token = 'x'}),
                    errors.IN_USE.type, 'the carried lease is still held on the survivor')
    t.assert_equals(fixture.acquire_verdict(survivor_cn, 'rs-carry', 3600, {token = 'PT'}), 'PT',
                    'the token carried across the crash still fences')
    survivor_cn:close()
end

-- test_exactly_one_survivor_serves_writes_after_the_loss checks that the loss
-- of one of three leaves one writable instance and not two: the election
-- hands the queue to the instance the suite found writable.
function gf.test_exactly_one_survivor_serves_writes_after_the_loss()
    local writers = {}
    for _, standby in ipairs(gf.standbys) do
        if fixture.ro_answer(standby) == 'false' then
            writers[#writers + 1] = standby.alias
        end
    end

    t.assert_equals(writers, {gf.rw.alias}, 'exactly one survivor serves writes')
end

-- test_the_survivor_answers_a_fresh_write checks that the promoted instance
-- takes an is_sync write of its own, so the lock service is writable again
-- with no operator action.
function gf.test_the_survivor_answers_a_fresh_write()
    local cn = fixture.connect(gf.rw, CALLER, CALLER_PASSWORD)

    t.assert_equals(fixture.acquire_verdict(cn, 'rs-fresh', 3600, {token = 'F'}), 'F',
                    'the promoted instance serves a write of its own')
    t.assert_equals(fixture.release_verdict(cn, 'rs-fresh', 'F'), 'released',
                    'and answers its own release')
    cn:close()
end

-- test_a_second_loss_leaves_no_writable_instance checks that below a majority
-- the survivor stays read-only and no lock write is served anywhere, the other
-- half of the quorum promise.
function gf.test_a_second_loss_leaves_no_writable_instance()
    gf.standbys[1].process:kill(9)
    local last = gf.standbys[2]
    fixture.wait_until(function()
        return fixture.ro_answer(last) == 'true'
    end, ('%s to report itself read-only'):format(last.alias), ELECTION_WINDOW)

    local cn = fixture.connect(last, CALLER, CALLER_PASSWORD)
    t.assert_equals(fixture.ro_answer(last), 'true', 'the last instance of three is not writable')
    fixture.call_core_error(cn, ACQUIRE, {'rs-quorum', TTL, {token = 'Q'}}, 'ClientError', 7)
    cn:close()
end
