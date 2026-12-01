-- Integration tests for what a CALLing client sees: results, stored
-- rows, and error type/code shapes over IPROTO. The suite boots a
-- real elected two-instance replicaset with the role active and
-- drives it through net.box only; instance state is read through the
-- admin console, never through the module under test.
local t = require('luatest')
local fiber = require('fiber')
local cbuilder = require('luatest.cbuilder')

local fixture = require('test.integration.cluster_fixture')
local errors = require('dlm.errors')

local g = t.group('dlm_wire')
local gf = t.group('dlm_failover')
local gl = t.group('dlm_single_node_no_election')

local ROLE = 'roles.dlm'
local ACQUIRE = 'dlm.acquire'
local RELEASE = 'dlm.release'

-- Bounds mirrored from the core, for boundary probes.
local MAX_NAME = string.rep('n', 255)
local LONG_NAME = string.rep('n', 256)
local MAX_TOKEN = string.rep('t', 255)
local LONG_TOKEN = string.rep('t', 256)
local TTL = 30

-- Accounts. CALLER is granted EXECUTE on the two stored procedures by
-- the cluster config, not by the module: the service never creates
-- users, roles or grants. STRANGER has no grants at all. `client` is
-- the cbuilder superuser, used only to probe procedure existence.
local CALLER = 'dlm_caller'
local CALLER_PASSWORD = 'callerpw'
local STRANGER = 'dlm_stranger'
local STRANGER_PASSWORD = 'strangerpw'
local ADMIN = 'client'
local ADMIN_PASSWORD = 'secret'

-- EXAMPLE_USER is the account the documented single-node example
-- declares. The no-election control calls as it, so what it hears is
-- what a CALLer holding exactly the example's grant would hear.
local EXAMPLE_USER = 'app_user'
local EXAMPLE_PASSWORD = 'secret'

-- Election failover is what a lock service needs: one RW instance at
-- a time, and an is_sync transaction only completes when some queue
-- owner confirms it. election_timeout is kept small so the failover
-- suite does not spend seconds waiting; synchro_quorum 1 because the
-- failover suite stops one of the two instances. `voter` pins
-- leadership to m1 for the main suite.
local function storage_config(opts)
    local b = cbuilder:new()
        :set_replicaset_option('replication.failover', 'election')
        :set_replicaset_option('replication.election_timeout', 1)
        :set_replicaset_option('replication.synchro_quorum', 1)
        :set_group_option(('credentials.users.%s'):format(CALLER), {
            password = CALLER_PASSWORD,
            privileges = {{
                permissions = {'execute'},
                functions = {ACQUIRE, RELEASE},
            }},
        })
        :set_group_option(('credentials.users.%s'):format(STRANGER), {
            password = STRANGER_PASSWORD,
        })
        :add_instance('m1', {roles = {ROLE}})
    if opts and opts.voter then
        b:add_instance('m2', {roles = {ROLE},
                              replication = {election_mode = 'voter'}})
    else
        b:add_instance('m2', {roles = {ROLE}})
    end
    return b:config()
end

local function find_rw(c, names)
    local found
    fixture.wait_until(function()
        for _, name in ipairs(names) do
            if c[name]:eval('return box.info.ro') == false then
                found = c[name]
                return true
            end
        end
        return false
    end, 'one of ' .. table.concat(names, '/') .. ' to be elected')
    return found
end

-- ANSWERED_AT_ONCE bounds a no-wait answer to one round trip; WAKE_SLACK
-- gives a waiter five poll ticks of slack against a loaded runner.
local ANSWERED_AT_ONCE = 0.5
local WAKE_SLACK = 0.5

local function timed_ok(cn, name, args)
    local out = fixture.timed_call(cn, name, args)
    t.assert(out.ok, ('CALL %s must succeed, got: %s'):format(name, tostring(out.res)))
    return out.res, out.elapsed
end

local function timed_error(cn, name, args, kind_type, kind_code)
    local out = fixture.timed_call(cn, name, args)
    t.assert(not out.ok, ('CALL %s must fail'):format(name))
    fixture.assert_wire_error(out.res, kind_type, kind_code)
    return out.res, out.elapsed, out.finished
end

-- timed_core_error is the same probe for an answer the core decided, so
-- its timing can be pinned next to a dlm verdict without confusing the
-- two pairs.
local function timed_core_error(cn, name, args, core_type, core_code)
    local out = fixture.timed_call(cn, name, args)
    t.assert(not out.ok, ('CALL %s must fail'):format(name))
    fixture.assert_core_error(out.res, core_type, core_code)
    return out.res, out.elapsed, out.finished
end

local function assert_at_once(elapsed, what)
    t.assert(elapsed < ANSWERED_AT_ONCE,
             ('%s must answer at once, took %.3f s'):format(what, elapsed))
end

local function assert_deadline_kept(elapsed, waited, max_oversleep, what)
    t.assert(elapsed >= waited and elapsed <= waited + max_oversleep,
             ('%s must hold the caller near its deadline, waited %.3f s')
             :format(what, elapsed))
end

-- waiter parks the CALL in its own fiber on its own connection: a
-- waiting CALL blocks, and the test's fiber must stay free to release.
local function waiter(args)
    local cn = fixture.connect(g.rw, CALLER, CALLER_PASSWORD)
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

-- The admin console is the only reader of lock state: a granted CALL
-- user deliberately cannot read the space itself.
local function row_of(srv, name)
    return srv:eval([[
        local row = box.space.dlm_locks:get(...)
        if row == nil then
            return nil
        end
        return {token = row[2], expires_at = row[3], acquired_at = row[4]}
    ]], {name})
end

-- stored_functions describes each dlm stored procedure the way the
-- schema does: its row and the count of grants that point at that row
-- by id. A drop and recreate moves the id and orphans the EXECUTE
-- grant the configuration declared; a pass that leaves the row alone
-- leaves the grant in place.
local function stored_functions(srv)
    return srv:eval([[
        local out = {}
        for _, fn in box.space._func:pairs() do
            if fn.name:find('^dlm') then
                local grants = 0
                for _, grant in box.space._priv:pairs() do
                    if grant.object_type == 'function'
                        and grant.object_id == fn.id then
                        grants = grants + 1
                    end
                end
                out[fn.name] = {id = fn.id, setuid = fn.setuid,
                                language = fn.language, body = fn.body,
                                grants = grants}
            end
        end
        return out
    ]])
end

g.before_all(function()
    g.cluster = fixture.start_cluster('wire_cluster', storage_config({voter = true}))
    g.m1, g.m2 = g.cluster.m1, g.cluster.m2
    g.rw = find_rw(g.cluster, {'m1', 'm2'})
    g.follower = (g.rw == g.m1) and g.m2 or g.m1
    g.caller = fixture.connect(g.rw, CALLER, CALLER_PASSWORD)
    g.stranger = fixture.connect(g.rw, STRANGER, STRANGER_PASSWORD)
    g.admin = fixture.connect(g.rw, ADMIN, ADMIN_PASSWORD)
end)

g.after_all(function()
    for _, cn in ipairs({g.caller, g.stranger, g.admin}) do
        if cn ~= nil then
            pcall(cn.close, cn)
        end
    end
    g.caller, g.stranger, g.admin = nil, nil, nil
    fixture.stop_cluster(g.cluster)
    g.cluster = nil
end)

-- test_role_registers_the_surface_on_both_instances checks that the
-- leader registered and the follower logged the replication path,
-- with no startup abort anywhere.
function g.test_role_registers_the_surface_on_both_instances()
    for _, srv in ipairs({g.m1, g.m2}) do
        t.assert_equals(srv:grep_log('Error applying role', math.huge), nil,
                        ('%s: apply must not raise'):format(srv.alias))
        t.assert_equals(srv:eval([[
            return box.space.dlm_locks ~= nil
                and box.func['dlm.acquire'] ~= nil
                and box.func['dlm.release'] ~= nil
        ]]), true, ('%s: space and both functions must exist'):format(srv.alias))
    end
    t.assert_equals(g.rw, g.m1, 'with m2 a voter, m1 must win the election')
    t.assert(g.m1:grep_log('dlm role applied on the RW instance',
                           math.huge) ~= nil,
             'the leader must log the applied line')
    t.assert(g.m2:grep_log('schema and functions come by replication',
                           math.huge) ~= nil,
             'the follower must log the replication line')
end

-- test_stored_procedures_are_exactly_two checks that the only
-- functions the role registers are the two dotted names; the core's
-- built-in _func rows are ignored.
function g.test_stored_procedures_are_exactly_two()
    local names = g.rw:eval([[
        local out = {}
        for _, row in box.space._func:pairs() do
            if row.name:find('^dlm') then
                out[#out + 1] = row.name
            end
        end
        table.sort(out)
        return out
    ]])
    t.assert_equals(names, {ACQUIRE, RELEASE})
end

-- test_globals_on_either_instance checks what a booted dlm role leaves in
-- the instance's globals: no global `dlm` table a CALL could use to bypass
-- the stored procedures, the GC hook key resolving to the cutter the
-- library exports, and that key answering a CALL with a refusal, so
-- installing it adds no name to the wire surface.
function g.test_globals_on_either_instance()
    for _, srv in ipairs({g.m1, g.m2}) do
        t.assert_equals(srv:eval('return rawget(_G, "dlm") == nil'), true,
                        ('%s: no global dlm table'):format(srv.alias))
        t.assert_equals(srv:eval([[
            return rawget(_G, 'dlm.iterate_expired')
                == require('dlm').iterate_expired
        ]]), true, ('%s: the GC hook key resolves to the exported cutter'):format(srv.alias))
    end
    local err = fixture.call_core_error(g.caller, 'dlm.iterate_expired', {'dlm_locks'},
                                        'AccessDeniedError', 42)
    t.assert(tostring(err):find('is denied', 1, true) ~= nil,
             ('the hook key answers as a name the CALLer has no grant on: %s')
             :format(tostring(err)))
end

-- test_a_second_registration_pass_leaves_the_rows_and_grants_alone
-- checks why creating the stored procedures is if_not_exists rather
-- than drop and create: a second pass must not move the function rows
-- nor touch the EXECUTE grants the configuration declares on them. A
-- drop orphans those grants, and the CALLer loses both procedures
-- until some later config pass re-issues them.
function g.test_a_second_registration_pass_leaves_the_rows_and_grants_alone()
    local before = stored_functions(g.rw)
    t.assert(before[ACQUIRE] ~= nil and before[ACQUIRE].grants > 0,
             'the configuration must have granted EXECUTE on dlm.acquire')
    t.assert(before[RELEASE] ~= nil and before[RELEASE].grants > 0,
             'the configuration must have granted EXECUTE on dlm.release')

    t.assert(g.rw:eval('return pcall(require("roles.dlm").apply)'),
             'the registration pass must not raise')

    t.assert_equals(stored_functions(g.rw), before,
                    'a second pass must leave the function rows and their grants alone')
    -- The grants being intact is what the CALLer feels: it is served
    -- right away, with no config pass in between.
    local granted = g.caller:call(ACQUIRE, {'second-pass', TTL, {token = 'T1'}})
    t.assert_equals(granted.token, 'T1',
                    'the CALLer keeps its grants across a second pass')
    g.caller:call(RELEASE, {'second-pass', 'T1'})
end

-- test_the_in_process_surface_serves_the_same_lock_as_the_wire checks
-- that require('dlm') inside an instance and CALL from outside are one
-- surface over one row: an in-process holder conflicts on the wire and
-- the wire can release its token, and a wire holder conflicts in
-- process and the module can release its row.
function g.test_the_in_process_surface_serves_the_same_lock_as_the_wire()
    local minted = g.rw:eval([[
        local dlm = require('dlm')
        local res = dlm.acquire('in-process', 30)
        local ok, err = pcall(dlm.acquire, 'in-process', 30,
                              {token = 'intruder'})
        return {token = res.token,
                conflict = ok and 'acquire succeeded' or err.type,
                code = ok and 0 or err.code}
    ]])
    t.assert_equals(#minted.token, 36,
                    'the in-process path mints a token of the same shape')
    t.assert_equals(minted.conflict, errors.IN_USE.type)
    t.assert_equals(minted.code, errors.IN_USE.code)
    fixture.assert_dlm_pair(minted.conflict, minted.code)
    fixture.call_error(g.caller, ACQUIRE,
                       {'in-process', TTL, {token = 'wire-token'}},
                       errors.IN_USE.type, errors.IN_USE.code)
    t.assert_equals(row_of(g.rw, 'in-process').token, minted.token,
                    'the wire reads the row the module wrote')
    t.assert(g.caller:call(RELEASE, {'in-process', minted.token}) == nil,
             'the wire releases a token minted in process')

    g.caller:call(ACQUIRE, {'wire-first', TTL, {token = 'wire-token'}})
    local released = g.rw:eval([[
        local dlm = require('dlm')
        local ok, err = pcall(dlm.acquire, 'wire-first', 30,
                              {token = 'other'})
        local done = {pcall(dlm.release, 'wire-first', 'wire-token')}
        return {conflict = ok and 'acquire succeeded' or err.type,
                release_ok = done[1], result = done[2]}
    ]])
    t.assert_equals(released.conflict, errors.IN_USE.type,
                    'a wire holder conflicts with an in-process acquire')
    t.assert_equals(released.release_ok, true)
    t.assert(released.result == nil, 'in-process release returns nothing')
    t.assert_equals(row_of(g.rw, 'wire-first'), nil,
                    'the in-process release deleted the wire row')
end

-- test_lock_space_is_declared_sync checks the is_sync flag on both
-- instances: it is part of the replicated schema.
function g.test_lock_space_is_declared_sync()
    for _, srv in ipairs({g.m1, g.m2}) do
        t.assert_equals(srv:eval([[
            local row = box.space._vspace.index.name:get{'dlm_locks'}
            return row ~= nil and row[6].is_sync == true
        ]]), true, ('%s: dlm_locks must be an is_sync space'):format(srv.alias))
    end
end

-- test_acquire_mints_a_uuid_token checks the generated-token path: a
-- 36-byte uuid string is stored as given.
function g.test_acquire_mints_a_uuid_token()
    local res = g.caller:call(ACQUIRE, {'minty', TTL})
    t.assert_type(res, 'table', 'a successful acquire returns a map')
    t.assert_equals(res.token:match('^[%x]+-[%x]+-[%x]+-[%x]+-[%x]+$') ~= nil,
                    true, 'the token must be a uuid string')
    t.assert_equals(#res.token, 36)
    t.assert_equals(next(res, 'token'), nil, 'the map must hold one key')
    local row = row_of(g.rw, 'minty')
    t.assert_equals(row.token, res.token, 'the stored token is the minted one')
    g.caller:call(RELEASE, {'minty', res.token})
end

-- test_acquire_adopts_the_supplied_token checks the verbatim
-- caller-token path.
function g.test_acquire_adopts_the_supplied_token()
    local res = g.caller:call(ACQUIRE, {'adopt', TTL, {token = 'MY-OWN-TOKEN'}})
    t.assert_equals(res.token, 'MY-OWN-TOKEN')
    t.assert_equals(row_of(g.rw, 'adopt').token, 'MY-OWN-TOKEN')
    g.caller:call(RELEASE, {'adopt', 'MY-OWN-TOKEN'})
end

-- test_acquire_foreign_token_reports_in_use checks the conflict: the
-- second holder is refused at once and the row is left alone.
function g.test_acquire_foreign_token_reports_in_use()
    local holder = g.caller:call(ACQUIRE, {'held', TTL, {token = 'T1'}})
    t.assert_equals(holder.token, 'T1')
    local err = fixture.call_error(g.caller, ACQUIRE,
                                   {'held', TTL, {token = 'T2'}}, errors.IN_USE.type, errors.IN_USE.code)
    t.assert(err.message:find('held') ~= nil,
             ('the message names the lock: %s'):format(err.message))
    t.assert_equals(row_of(g.rw, 'held').token, 'T1', 'the holder keeps the row')
    g.caller:call(RELEASE, {'held', 'T1'})
end

-- test_acquire_without_a_token_on_held_lock_reports_in_use checks that
-- an absent token never matches: a call that presents no token
-- conflicts like any foreign one.
function g.test_acquire_without_a_token_on_held_lock_reports_in_use()
    local held = g.caller:call(ACQUIRE, {'nilheld', TTL, {token = 'T1'}})
    t.assert_equals(held.token, 'T1')
    fixture.call_error(g.caller, ACQUIRE, {'nilheld', TTL}, errors.IN_USE.type, errors.IN_USE.code)
    t.assert_equals(row_of(g.rw, 'nilheld').token, 'T1')
    g.caller:call(RELEASE, {'nilheld', 'T1'})
end

-- test_acquire_refresh_converges_on_the_same_token checks that the
-- same token re-acquiring its own lock never conflicts and never
-- mints a second token.
function g.test_acquire_refresh_converges_on_the_same_token()
    local taken = g.caller:call(ACQUIRE, {'refresh', TTL, {token = 'T1'}})
    t.assert_equals(taken.token, 'T1')
    local again = g.caller:call(ACQUIRE, {'refresh', TTL, {token = 'T1'}})
    t.assert_equals(again.token, 'T1')
    local rows = g.rw:eval([[
        return #box.space.dlm_locks:select('refresh')
    ]])
    t.assert_equals(rows, 1, 'refresh never forks a second row')
    g.caller:call(RELEASE, {'refresh', 'T1'})
end

-- test_acquire_refresh_moves_expiry_keeps_history checks the lease
-- arithmetic of a refresh: expires_at extends, acquired_at and the
-- token stay.
function g.test_acquire_refresh_moves_expiry_keeps_history()
    g.caller:call(ACQUIRE, {'lease', TTL, {token = 'T1'}})
    local before = row_of(g.rw, 'lease')
    fiber.sleep(0.5)
    g.caller:call(ACQUIRE, {'lease', TTL, {token = 'T1'}})
    local after = row_of(g.rw, 'lease')
    t.assert(after.expires_at > before.expires_at,
             ('expires_at must move: %s -> %s')
             :format(before.expires_at, after.expires_at))
    t.assert_equals(after.acquired_at, before.acquired_at,
                    'acquired_at must survive a refresh')
    t.assert_equals(after.token, 'T1')
    g.caller:call(RELEASE, {'lease', 'T1'})
end

-- test_release_returns_nothing checks the success shape on the wire:
-- net.box decodes a nil procedure result into box.NULL, a cdata that
-- compares equal to nil and carries nothing.
function g.test_release_returns_nothing()
    g.caller:call(ACQUIRE, {'gone', TTL, {token = 'T1'}})
    local res = g.caller:call(RELEASE, {'gone', 'T1'})
    t.assert(res == nil, 'a released lock must return nothing')
    t.assert_equals(row_of(g.rw, 'gone'), nil, 'the row is deleted')
end

-- test_release_unknown_lock_reports_not_found checks that releasing
-- what nobody holds is NOT_FOUND whichever token is presented, and
-- that release creates nothing.
function g.test_release_unknown_lock_reports_not_found()
    fixture.call_error(g.caller, RELEASE, {'never-taken', 'T1'},
                       errors.NOT_FOUND.type, errors.NOT_FOUND.code)
    fixture.call_error(g.caller, RELEASE, {'never-taken', 'OTHER'},
                       errors.NOT_FOUND.type, errors.NOT_FOUND.code)
    t.assert_equals(row_of(g.rw, 'never-taken'), nil)
end

-- test_release_expired_lock_reports_not_found checks the real-time
-- expiry path: a dead lock answers NOT_FOUND to its own former
-- holder, and the stale row stays for whoever re-acquires it.
function g.test_release_expired_lock_reports_not_found()
    local res = g.caller:call(ACQUIRE, {'shortlived', 2, {token = 'T1'}})
    t.assert_equals(res.token, 'T1')
    fiber.sleep(3)
    local err = fixture.call_error(g.caller, RELEASE, {'shortlived', 'T1'},
                                   errors.NOT_FOUND.type, errors.NOT_FOUND.code)
    t.assert(err.message:find('expired') ~= nil,
             ('the message must say why: %s'):format(err.message))
    t.assert_equals(row_of(g.rw, 'shortlived').token, 'T1',
                    'no janitor: the dead row is left in place')
    local res2 = g.caller:call(ACQUIRE, {'shortlived', TTL, {token = 'T2'}})
    t.assert_equals(res2.token, 'T2', 'the expired name is free to take')
    g.caller:call(RELEASE, {'shortlived', 'T2'})
end

-- test_acquire_takes_over_an_expired_lock checks the same takeover
-- with an artificial old clock value instead of waiting: the token of
-- a dead lock is not honoured.
function g.test_acquire_takes_over_an_expired_lock()
    g.caller:call(ACQUIRE, {'dead', TTL, {token = 'T1'}})
    g.rw:eval([[
        box.space.dlm_locks:put({'dead', 'T1', 1, 1})
    ]])
    t.assert_equals(row_of(g.rw, 'dead').token, 'T1',
                    'the dead row is still in the space')
    local res = g.caller:call(ACQUIRE, {'dead', TTL, {token = 'T2'}})
    t.assert_equals(res.token, 'T2', 'the expired name is taken over')
    t.assert_equals(row_of(g.rw, 'dead').token, 'T2')
    g.caller:call(RELEASE, {'dead', 'T2'})
end

-- test_release_superseded_token_reports_stale_token checks that the
-- old holder is fenced out after a takeover.
function g.test_release_superseded_token_reports_stale_token()
    g.caller:call(ACQUIRE, {'superseded', TTL, {token = 'T2'}})
    local err = fixture.call_error(g.caller, RELEASE, {'superseded', 'T1'},
                                   errors.STALE_TOKEN.type, errors.STALE_TOKEN.code)
    t.assert(err.message:find('superseded') ~= nil,
             ('the message names the lock: %s'):format(err.message))
    t.assert_equals(row_of(g.rw, 'superseded').token, 'T2',
                    'the failed release leaves the new holder alone')
    g.caller:call(RELEASE, {'superseded', 'T2'})
end

-- test_argument_errors_report_over_the_wire checks that name, ttl, the
-- options map and the argument count are refused over CALL at once and
-- before a row is touched, and that neither ttl nor timeout is clamped.
function g.test_argument_errors_report_over_the_wire()
    local bad = {
        {'name empty', ACQUIRE, {'', TTL, {token = 'T1'}}},
        {'name too long', ACQUIRE, {LONG_NAME, TTL, {token = 'T1'}}},
        {'one argument', ACQUIRE, {'arity1'}},
        {'four arguments', ACQUIRE, {'arity4', TTL, {token = 'T1'}, 'extra'}},
        {'ttl is a wire NULL', ACQUIRE, {'badttl', box.NULL, {token = 'T1'}}},
        {'ttl 0', ACQUIRE, {'badttl', 0, {token = 'T1'}}},
        {'ttl fractional', ACQUIRE, {'badttl', 30.5, {token = 'T1'}}},
        {'ttl a string', ACQUIRE, {'badttl', 'thirty', {token = 'T1'}}},
        {'token empty', ACQUIRE, {'badtoken', TTL, {token = ''}}},
        {'token too long', ACQUIRE, {'badtoken', TTL, {token = LONG_TOKEN}}},
        {'token a number', ACQUIRE, {'badtoken', TTL, {token = 7}}},
        -- The options map accepts token and timeout, nothing else, and
        -- neither of them takes a value outside its contract. A wire
        -- NULL is a value, not an absence, in a map value and in the
        -- options argument position alike.
        {'options is a token string', ACQUIRE, {'badopts', TTL, 'T1'}},
        {'options is a long string', ACQUIRE, {'badopts', TTL, LONG_TOKEN}},
        {'options is a number', ACQUIRE, {'badopts', TTL, 7}},
        {'options is a boolean', ACQUIRE, {'badopts', TTL, true}},
        {'options is an array part', ACQUIRE, {'badopts', TTL, {'token'}}},
        {'option key mistyped', ACQUIRE, {'badopts', TTL, {tiemout = 5}}},
        {'option token is NULL', ACQUIRE, {'badopts', TTL, {token = box.NULL}}},
        {'option timeout is NULL', ACQUIRE, {'badopts', TTL, {timeout = box.NULL}}},
        {'options argument is NULL', ACQUIRE, {'badopts', TTL, box.NULL}},
        {'timeout negative', ACQUIRE, {'badopts', TTL, {timeout = -1}}},
        {'timeout fractional', ACQUIRE, {'badopts', TTL, {timeout = 0.5}}},
        {'timeout a string', ACQUIRE, {'badopts', TTL, {timeout = '30'}}},
        {'timeout a boolean', ACQUIRE, {'badopts', TTL, {timeout = true}}},
        {'release one argument', RELEASE, {'arity1'}},
        {'release three arguments', RELEASE, {'arity3', 'T1', 'extra'}},
        {'release token too long', RELEASE, {'badtoken', LONG_TOKEN}},
    }
    for _, probe in ipairs(bad) do
        local _, elapsed = timed_error(g.caller, probe[2], probe[3],
                                       errors.ILLEGAL_PARAMS.type, errors.ILLEGAL_PARAMS.code)
        assert_at_once(elapsed, ('%s on %s'):format(probe[1], probe[2]))
    end
    for _, name in ipairs({'arity1', 'badttl', 'badtoken', 'badopts'}) do
        t.assert_equals(row_of(g.rw, name), nil,
                        ('%s: a rejected CALL writes no row'):format(name))
    end

    g.caller:call(ACQUIRE, {MAX_NAME, TTL, {token = MAX_TOKEN}})
    g.caller:call(RELEASE, {MAX_NAME, MAX_TOKEN})
    -- A long lease is taken as asked: nothing is clamped here.
    g.caller:call(ACQUIRE, {'longttl', 30 * 24 * 3600, {token = 'T1'}})
    g.caller:call(RELEASE, {'longttl', 'T1'})
end

-- test_typed_errors_survive_the_wire checks that every kind arrives
-- with its type and code intact through IPROTO.
function g.test_typed_errors_survive_the_wire()
    g.caller:call(ACQUIRE, {'typed', TTL, {token = 'T1'}})
    local probes = {
        {errors.IN_USE.type, errors.IN_USE.code, ACQUIRE, {'typed', TTL, {token = 'T2'}}},
        {errors.NOT_FOUND.type, errors.NOT_FOUND.code, RELEASE, {'absent-typed', 'T1'}},
        {errors.STALE_TOKEN.type, errors.STALE_TOKEN.code, RELEASE, {'typed', 'T2'}},
        {errors.ILLEGAL_PARAMS.type, errors.ILLEGAL_PARAMS.code, ACQUIRE, {'typed', 0, {token = 'T1'}}},
        {errors.ILLEGAL_PARAMS.type, errors.ILLEGAL_PARAMS.code, RELEASE, {'typed'}},
    }
    for _, probe in ipairs(probes) do
        local kind_type, kind_code, name, args = probe[1], probe[2],
                                                 probe[3], probe[4]
        local err = fixture.call_error(g.caller, name, args, kind_type, kind_code)
        t.assert_equals(err.base_type, 'CustomError',
                        ('a typed %s must come from box.error.new')
                        :format(kind_type))
        t.assert(err.message ~= nil and err.message ~= '',
                 'the message must be there even if informational')
    end
    g.caller:call(RELEASE, {'typed', 'T1'})
end

-- test_stored_procedure_names_are_not_callable checks that names
-- outside the registered two are the core's "is not defined" answer
-- for a superuser: init, free and module internals are not wire names.
function g.test_stored_procedure_names_are_not_callable()
    for _, name in ipairs({'dlm', 'dlm_acquire', 'dlm.list', 'dlm.acquireX',
                           'acquire', 'dlm.init', 'dlm.free', 'init',
                           'free'}) do
        local err = fixture.call_core_error(g.admin, name, {}, 'ClientError', 33)
        t.assert(err.message:find('is not defined') ~= nil,
                 ('the not-defined error is expected for %s, got: %s')
                 :format(name, err.message))
    end
end

-- test_ungranted_user_is_denied_before_anything_else checks the
-- access model: the grant is checked before anything else, so an
-- account without EXECUTE never reaches the procedures, and even a
-- granted account gets the denial -- not the not-defined answer --
-- for names outside its grant.
function g.test_ungranted_user_is_denied_before_anything_else()
    g.caller:call(ACQUIRE, {'fenced', TTL, {token = 'T1'}})
    for _, probe in ipairs({
        {ACQUIRE, {'fenced', TTL, {token = 'T9'}}},
        {RELEASE, {'fenced', 'T1'}},
    }) do
        local err = fixture.call_core_error(g.stranger, probe[1], probe[2],
                                            'AccessDeniedError', 42)
        t.assert(err.message:find('Execute access to function') ~= nil,
                 ('the core denial is expected, got: %s'):format(err.message))
    end
    local err = fixture.call_core_error(g.caller, 'dlm.acquireX', {},
                                        'AccessDeniedError', 42)
    t.assert(err.message:find('denied') ~= nil,
             ('a name outside the grant must stay denied, got: %s')
             :format(err.message))
    g.caller:call(RELEASE, {'fenced', 'T1'})
end

-- test_granted_user_without_space_rights_writes_through_the_function
-- checks the setuid contract: a config-granted CALL can change lock
-- state but cannot read the space behind it.
function g.test_granted_user_without_space_rights_writes_through_the_function()
    g.caller:call(ACQUIRE, {'setuid', TTL, {token = 'T1'}})
    local ok, read_err = pcall(function()
        return g.caller.space.dlm_locks:select{}
    end)
    t.assert(not ok, 'a CALL grant must not read dlm_locks directly')
    fixture.assert_core_error(read_err, 'AccessDeniedError', 42)
    t.assert(read_err.message:find("Read access to space 'dlm_locks'") ~= nil,
             ('the denial must be about the space: %s')
             :format(read_err.message))
    g.caller:call(RELEASE, {'setuid', 'T1'})
end

-- test_free_window_reports_not_initialized checks the gap between
-- free() and the next init(): the procedures stay callable and say
-- NOT_INITIALIZED, they do not fail as missing names.
function g.test_free_window_reports_not_initialized()
    g.rw:eval('require("dlm").free()')
    fixture.call_error(g.caller, ACQUIRE, {'gap', TTL, {token = 'T1'}},
                       errors.NOT_INITIALIZED.type, errors.NOT_INITIALIZED.code)
    fixture.call_error(g.caller, RELEASE, {'gap', 'T1'},
                       errors.NOT_INITIALIZED.type, errors.NOT_INITIALIZED.code)
    for _, srv in ipairs({g.m1, g.m2}) do
        t.assert_equals(srv:eval([[
            return box.space.dlm_locks == nil
                and box.func['dlm.acquire'] ~= nil
                and box.func['dlm.release'] ~= nil
        ]]), true, ('%s: free drops the space only'):format(srv.alias))
    end
    g.rw:eval('require("dlm").init()')
    g.caller:call(ACQUIRE, {'gap', TTL, {token = 'T1'}})
    g.caller:call(RELEASE, {'gap', 'T1'})
end

-- test_free_and_init_are_idempotent checks that repeated passes of
-- both leave a working surface.
function g.test_free_and_init_are_idempotent()
    g.rw:eval('require("dlm").free(); require("dlm").init()')
    g.rw:eval('require("dlm").free(); require("dlm").init()')
    local cycled = g.caller:call(ACQUIRE, {'cycles', TTL, {token = 'T1'}})
    t.assert_equals(cycled.token, 'T1')
    g.caller:call(RELEASE, {'cycles', 'T1'})
end

-- test_follower_refuses_writes_at_the_procedure checks that a CALL
-- on the follower reaches the function and dies on the core
-- read-only error, without leaving a row on the leader.
function g.test_follower_refuses_writes_at_the_procedure()
    local cn = fixture.connect(g.follower, CALLER, CALLER_PASSWORD)
    local err = fixture.call_core_error(cn, ACQUIRE, {'roproc', TTL, {token = 'T1'}},
                                        'ClientError', 7)
    t.assert(err.message:find('read%-only') ~= nil,
             ('the core read-only error is expected, got: %s')
             :format(err.message))
    cn:close()
    t.assert_equals(row_of(g.rw, 'roproc'), nil, 'no side effect on the leader')
end

-- test_follower_init_and_free_report_read_only checks that the local
-- management functions raise the typed READ_ONLY on a follower.
function g.test_follower_init_and_free_report_read_only()
    local verdicts = g.follower:eval([[
        local out = {}
        for _, what in ipairs({'init', 'free'}) do
            local ok, err = pcall(require('dlm')[what])
            out[#out + 1] = tostring(not ok) .. '/' ..
                            tostring(err and err.type) .. '/' ..
                            tostring(err and err.code)
        end
        return table.concat(out, ' ')
    ]])
    local read_only = ('true/%s/%s')
        :format(errors.READ_ONLY.type, errors.READ_ONLY.code)
    t.assert_equals(verdicts, read_only .. ' ' .. read_only)
end

-- test_immediate_conflict_never_waits checks that an absent options map
-- and a timeout of 0 both answer a conflict at once.
function g.test_immediate_conflict_never_waits()
    local holder = g.caller:call(ACQUIRE, {'nowait', TTL, {token = 'A'}})
    t.assert_equals(holder.token, 'A')

    local _, elapsed = timed_error(g.caller, ACQUIRE, {'nowait', TTL},
                                   errors.IN_USE.type, errors.IN_USE.code)
    assert_at_once(elapsed, 'a conflict with no options map')
    _, elapsed = timed_error(g.caller, ACQUIRE, {'nowait', TTL, {timeout = 0}},
                             errors.IN_USE.type, errors.IN_USE.code)
    assert_at_once(elapsed, 'a conflict with timeout 0')

    t.assert_equals(row_of(g.rw, 'nowait').token, 'A', 'the holder keeps the row')
    g.caller:call(RELEASE, {'nowait', 'A'})
end

-- test_the_wire_refuses_the_old_argument_shape checks that a token string
-- or a mistyped option key is refused at once and writes no row.
function g.test_the_wire_refuses_the_old_argument_shape()
    local holder = g.caller:call(ACQUIRE, {'oldshape', TTL, {token = 'A'}})
    t.assert_equals(holder.token, 'A')

    local _, elapsed = timed_error(g.caller, ACQUIRE, {'oldshape', TTL, 'T1'},
                                   errors.ILLEGAL_PARAMS.type, errors.ILLEGAL_PARAMS.code)
    assert_at_once(elapsed, 'a token where the options map belongs')
    _, elapsed = timed_error(g.caller, ACQUIRE, {'oldshape', TTL, {tiemout = 5}},
                             errors.ILLEGAL_PARAMS.type, errors.ILLEGAL_PARAMS.code)
    assert_at_once(elapsed, 'a mistyped option name')
    _, elapsed = timed_error(g.caller, ACQUIRE, {'wire-free', TTL, 'T1'},
                             errors.ILLEGAL_PARAMS.type, errors.ILLEGAL_PARAMS.code)
    assert_at_once(elapsed, 'a token where the options map belongs, free name')

    t.assert_equals(row_of(g.rw, 'wire-free'), nil, 'a refused CALL writes no row')
    t.assert_equals(row_of(g.rw, 'oldshape').token, 'A', 'the held row is untouched')
    g.caller:call(RELEASE, {'oldshape', 'A'})
end

-- test_a_release_wakes_a_waiter checks that the waiter takes a lock let
-- go by hand on the poll-tick scale, not on the lease scale.
function g.test_a_release_wakes_a_waiter()
    local holder = g.caller:call(ACQUIRE, {'waited', TTL, {token = 'A'}})
    t.assert_equals(holder.token, 'A')
    local w = waiter({'waited', TTL, {token = 'W', timeout = 5}})
    fiber.sleep(0.5)
    g.caller:call(RELEASE, {'waited', 'A'})
    local released_at = fiber.time()

    local out = w.join()
    w.cn:close()
    t.assert(out.ok, ('the waiter must be granted, got: %s'):format(tostring(out.res)))
    t.assert_equals(out.res.token, 'W')
    t.assert(out.finished - released_at <= WAKE_SLACK,
             ('the waiter woke %.3f s after the release, within %s s of it')
             :format(out.finished - released_at, WAKE_SLACK))
    t.assert_equals(row_of(g.rw, 'waited').token, 'W', 'the waiter holds the row')
    fixture.call_error(g.caller, RELEASE, {'waited', 'A'},
                       errors.STALE_TOKEN.type, errors.STALE_TOKEN.code)
    g.caller:call(RELEASE, {'waited', 'W'})
end

-- test_an_expiry_wakes_a_waiter_without_a_release checks that the death
-- of a lease is the wake-up: the takeover happens at the expiry, not at
-- the waiter's own deadline.
function g.test_an_expiry_wakes_a_waiter_without_a_release()
    local holder = g.caller:call(ACQUIRE, {'dying', 2})
    t.assert_equals(#holder.token, 36, 'the lease runs on a minted token')
    local w = waiter({'dying', TTL, {token = 'W', timeout = 5}})

    local out = w.join()
    w.cn:close()
    t.assert(out.ok, ('the waiter must take the dead lease, got: %s')
             :format(tostring(out.res)))
    t.assert(out.elapsed >= 1.8,
             ('the takeover waits for the lease, only %.3f s passed')
             :format(out.elapsed))
    t.assert(out.elapsed <= 3,
             ('the takeover wakes at the expiry, not at its deadline, %.3f s')
             :format(out.elapsed))
    t.assert_equals(row_of(g.rw, 'dying').token, 'W', 'the waiter holds the row')

    fixture.call_error(g.caller, RELEASE, {'dying', holder.token},
                       errors.STALE_TOKEN.type, errors.STALE_TOKEN.code)
    local refreshed, elapsed = timed_ok(g.caller, ACQUIRE,
                                       {'dying', TTL, {token = 'W', timeout = 5}})
    t.assert_equals(refreshed.token, 'W')
    assert_at_once(elapsed, 'a refresh by the holder itself')
    g.caller:call(RELEASE, {'dying', 'W'})
end

-- test_a_waited_conflict_is_a_plain_in_use checks that running out of
-- patience reports the immediate IN_USE at the deadline asked for, with
-- the row left alone.
function g.test_a_waited_conflict_is_a_plain_in_use()
    local holder = g.caller:call(ACQUIRE, {'impatient', TTL, {token = 'A'}})
    t.assert_equals(holder.token, 'A')
    local err, elapsed = timed_error(g.caller, ACQUIRE,
                                     {'impatient', TTL, {token = 'W', timeout = 1}},
                                     errors.IN_USE.type, errors.IN_USE.code)
    assert_deadline_kept(elapsed, 1, 1, 'a caller that waited and lost')
    t.assert(err.message:find('impatient') ~= nil,
             ('the message names the lock: %s'):format(err.message))
    t.assert_equals(row_of(g.rw, 'impatient').token, 'A', 'waiting wrote nothing')

    fixture.call_error(g.caller, RELEASE, {'impatient', 'W'},
                       errors.STALE_TOKEN.type, errors.STALE_TOKEN.code)
    g.caller:call(RELEASE, {'impatient', 'A'})
end

-- test_a_refresh_never_waits checks that a caller holding the lease is
-- never made to wait behind itself, however much patience it carries.
function g.test_a_refresh_never_waits()
    local holder = g.caller:call(ACQUIRE, {'selfwait', TTL, {token = 'A'}})
    t.assert_equals(holder.token, 'A')
    local before = row_of(g.rw, 'selfwait')

    local refreshed, elapsed = timed_ok(g.caller, ACQUIRE,
                                        {'selfwait', TTL, {token = 'A', timeout = 10}})
    t.assert_equals(refreshed.token, 'A')
    assert_at_once(elapsed, 'a refresh carrying a long patience')
    local after = row_of(g.rw, 'selfwait')
    t.assert(after.expires_at > before.expires_at,
             'the refresh still moved the expiry it was asked to move')
    t.assert_equals(after.acquired_at, before.acquired_at)
    g.caller:call(RELEASE, {'selfwait', 'A'})
end

-- test_concurrent_waiters_have_one_winner checks that the wait queues
-- nobody: one waiter wins the race, the rest are refused at their own
-- deadlines.
function g.test_concurrent_waiters_have_one_winner()
    local holder = g.caller:call(ACQUIRE, {'race', TTL, {token = 'A'}})
    t.assert_equals(holder.token, 'A')
    local waiting = {}
    for _, token in ipairs({'W1', 'W2', 'W3'}) do
        waiting[#waiting + 1] = waiter({'race', TTL, {token = token, timeout = 5}})
    end
    fiber.sleep(0.5)
    g.caller:call(RELEASE, {'race', 'A'})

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
    t.assert_equals(granted[1].res.token, row_of(g.rw, 'race').token,
                    'the granted waiter is the one holding the row')
    t.assert_equals(#refused, 2, 'the other two are refused')
    for _, out in ipairs(refused) do
        fixture.assert_wire_error(out.res, errors.IN_USE.type, errors.IN_USE.code)
        assert_deadline_kept(out.elapsed, 5, 2, 'a waiter that lost the race')
    end
    g.caller:call(RELEASE, {'race', granted[1].res.token})
end

-- test_a_missing_space_ends_a_wait_at_once checks that a waiter is not
-- held by a service whose storage is gone: NOT_INITIALIZED precedes any
-- waiting.
function g.test_a_missing_space_ends_a_wait_at_once()
    g.rw:eval('require("dlm").free()')
    local _, elapsed = timed_error(g.caller, ACQUIRE,
                                   {'gapwait', TTL, {token = 'W', timeout = 5}},
                                   errors.NOT_INITIALIZED.type, errors.NOT_INITIALIZED.code)
    assert_at_once(elapsed, 'a waiter with no space behind it')

    g.rw:eval('require("dlm").init()')
    local granted = g.caller:call(ACQUIRE, {'gapwait', TTL, {token = 'W', timeout = 5}})
    t.assert_equals(granted.token, 'W', 'the surface answers again after init')
    g.caller:call(RELEASE, {'gapwait', 'W'})
end

-- test_a_follower_waits_and_reports_the_same checks that the wait is
-- local to the instance that got the CALL: a follower polls the copy it
-- can read, and nothing is routed.
function g.test_a_follower_waits_and_reports_the_same()
    local holder = g.caller:call(ACQUIRE, {'fwaiting', TTL, {token = 'A'}})
    t.assert_equals(holder.token, 'A')
    fixture.wait_until(function()
        return row_of(g.follower, 'fwaiting') ~= nil
    end, 'the held row to reach the follower')

    local cn = fixture.connect(g.follower, CALLER, CALLER_PASSWORD)
    local _, elapsed = timed_error(cn, ACQUIRE,
                                   {'fwaiting', TTL, {token = 'W', timeout = 1}},
                                   errors.IN_USE.type, errors.IN_USE.code)
    assert_deadline_kept(elapsed, 1, 1, 'a waiter on the follower')

    local err, write_elapsed = timed_core_error(
        cn, ACQUIRE, {'fwriting', TTL, {token = 'W', timeout = 1}},
        'ClientError', 7)
    assert_at_once(write_elapsed, 'a follower polling towards a write it may not make')
    t.assert(err.message:find('read%-only') ~= nil,
             ('the core read-only error is expected, got: %s'):format(err.message))
    cn:close()

    local held = row_of(g.rw, 'fwaiting')
    t.assert_equals(held.token, 'A', 'the row on the leader is untouched')
    t.assert_equals(row_of(g.rw, 'fwriting'), nil, 'the follower wrote nothing')
    g.caller:call(RELEASE, {'fwaiting', 'A'})
end

-- test_an_orphaned_waiter_still_takes_the_lock pins a core behavior the
-- wait leans on: a CALL keeps running after the client goes away, so a
-- waiter whose answer was lost can still win the lock. A Tarantool that
-- starts cancelling CALLs on disconnect fails here.
function g.test_an_orphaned_waiter_still_takes_the_lock()
    local holder = g.caller:call(ACQUIRE, {'orphan', 2, {token = 'A'}})
    t.assert_equals(holder.token, 'A')
    local w = waiter({'orphan', TTL, {token = 'W', timeout = 4}})
    fiber.sleep(1)
    w.cn:close()

    fixture.wait_until(function()
        local row = row_of(g.rw, 'orphan')
        return row ~= nil and row.token == 'W'
    end, 'the orphaned waiter to take the dead lease', 2)
    local row = row_of(g.rw, 'orphan')
    t.assert_equals(row.expires_at - row.acquired_at, TTL,
                    'the grant an orphan wins obeys the ttl it asked for')

    -- That CALL has no client left to answer.
    local out = w.join()
    t.assert(not out.ok, 'the orphaned CALL has nobody to answer')
    g.caller:call(RELEASE, {'orphan', 'W'})
end

-- The failover suite runs its own cluster without a voter: either
-- instance may lead and the survivor must be able to win.
gf.before_all(function()
    gf.cluster = fixture.start_cluster('failover_cluster', storage_config())
    gf.rw = find_rw(gf.cluster, {'m1', 'm2'})
    gf.standby = nil
    for _, name in ipairs({'m1', 'm2'}) do
        if gf.cluster[name] ~= gf.rw then
            gf.standby = gf.cluster[name]
        end
    end
    t.assert_type(gf.standby, 'table', 'exactly one leader')
end)

gf.after_all(function()
    fixture.stop_cluster(gf.cluster)
    gf.cluster = nil
end)

-- test_failover_keeps_the_lock_table checks that after the leader
-- dies the survivor serves the same rows and the same tokens, and
-- new writes complete there.
function gf.test_failover_keeps_the_lock_table()
    local cn = fixture.connect(gf.rw, CALLER, CALLER_PASSWORD)
    t.assert_equals(cn:call(ACQUIRE, {'carry', 3600, {token = 'T1'}}).token, 'T1')
    cn:close()

    fixture.wait_until(function()
        return gf.standby:eval(
            'return box.space.dlm_locks:get{"carry"} ~= nil')
    end, 'the row to reach the standby')

    gf.rw:stop()
    fixture.wait_until(function()
        return gf.standby:eval('return box.info.ro') == false
    end, ('%s to win the election'):format(gf.standby.alias), 30)
    t.assert_equals(gf.standby:grep_log('Error applying role', math.huge), nil,
                    'the survivor must not have re-registered anything')

    local cn2 = fixture.connect(gf.standby, CALLER, CALLER_PASSWORD)
    local row = cn2:call(ACQUIRE, {'carry', 3600, {token = 'T1'}})
    t.assert_equals(row.token, 'T1', 'the token still fences on the new leader')
    fixture.call_error(cn2, ACQUIRE, {'carry', 3600, {token = 'T2'}},
                       errors.IN_USE.type, errors.IN_USE.code)
    local res = cn2:call(ACQUIRE, {'fresh-after-failover', 3600})
    t.assert_equals(#res.token, 36, 'minting works on the new leader')
    t.assert(cn2:call(RELEASE, {'carry', 'T1'}) == nil)
    cn2:call(RELEASE, {'fresh-after-failover', res.token})
    cn2:close()
end

-- The no-election suite is the negative control for the single-node
-- example: it boots exactly the configuration README.md documents, with
-- replication.failover removed, and shows that it is the election rather
-- than the instance count that makes a lock write possible.
gl.before_all(function()
    local cfg = fixture.add_harness_superuser(fixture.single_node_example())
    cfg.replication.failover = nil
    gl.cluster = fixture.start_cluster('single_node_no_election', cfg)
end)

gl.after_all(function()
    fixture.stop_cluster(gl.cluster)
    gl.cluster = nil
end)

-- test_no_election_refuses_sync_writes checks that the documented
-- example without an election still registers the space and both stored
-- procedures, that a CALL by the account the example grants reaches the
-- write path rather than a denial - exactly that EXECUTE is all a CALLer
-- needs - and that the is_sync write dies on the unclaimed
-- synchronous-transaction queue leaving nothing behind.
function gl.test_no_election_refuses_sync_writes()
    local solo = gl.cluster.solo
    t.assert_equals(solo:eval([[
        return box.space.dlm_locks ~= nil
            and box.func['dlm.acquire'] ~= nil
            and box.func['dlm.release'] ~= nil
    ]]), true, 'the lone instance still registers the surface')
    t.assert_equals(solo:eval([[
        return box.space._vspace.index.name:get{'dlm_locks'}[6].is_sync
    ]]), true, 'the space is declared sync even here')

    local cn = fixture.connect(solo, EXAMPLE_USER, EXAMPLE_PASSWORD)
    local err = fixture.call_core_error(cn, ACQUIRE, {'lonely', TTL, {token = 'T1'}},
                                        'ClientError', 227)
    t.assert(err.message:find('synchronous transaction queue') ~= nil,
             ('the unclaimed-queue error is expected, got: %s')
             :format(err.message))
    cn:close()
    t.assert_equals(solo:eval('return box.space.dlm_locks:len()'), 0,
                    'the failed acquire leaves nothing')
end

-- surface_state says whether an instance holds the space and both
-- stored procedures, however they got there.
local function surface_state(srv)
    return srv:eval([[
        return box.space.dlm_locks ~= nil
            and box.func['dlm.acquire'] ~= nil
            and box.func['dlm.release'] ~= nil
    ]])
end

-- drop_surface takes the whole surface away on the master. It is a
-- schema write, so the follower loses the surface the same way.
local function drop_surface(srv)
    srv:eval([[
        box.schema.func.drop('dlm.acquire', {if_exists = true})
        box.schema.func.drop('dlm.release', {if_exists = true})
        box.space.dlm_locks:drop()
    ]])
end

-- The deferred-registration suite covers the watcher: a config pass
-- that finds the instance read-only registers nothing, and the
-- registration is left to the box.status delivery that reports the
-- instance read-write. The suite also pins the other half of that
-- rule: a delivery that reports read-write without the instance
-- entering read-write registers nothing, so a surface someone dropped
-- stays dropped and the follower can actually see the drop.
local gd = t.group('dlm_deferred_registration')

gd.before_all(function()
    gd.cluster = fixture.start_cluster('deferred_registration', storage_config())
    gd.rw = find_rw(gd.cluster, {'m1', 'm2'})
    gd.standby = nil
    for _, name in ipairs({'m1', 'm2'}) do
        if gd.cluster[name] ~= gd.rw then
            gd.standby = gd.cluster[name]
        end
    end
    t.assert_type(gd.standby, 'table', 'exactly one master at start')
end)

gd.after_all(function()
    fixture.stop_cluster(gd.cluster)
    gd.cluster = nil
end)

-- test_a_hole_is_not_rebuilt_while_the_master_stays_rw checks the half
-- of the watcher rule that keeps a failover test honest: once the
-- master has registered, a box.status delivery that reports
-- read-write without a read-only delivery in between must not write a
-- schema. Election chatter broadcasts that status at unpredictable
-- moments, and a role that treats it as a reason to register rebuilds
-- a surface the test just dropped, within a tenth of a second, so the
-- follower never shows the drop at all.
function gd.test_a_hole_is_not_rebuilt_while_the_master_stays_rw()
    for _, srv in ipairs({gd.rw, gd.standby}) do
        fixture.wait_until(function()
            return surface_state(srv)
        end, ('%s to hold the surface registered at boot'):format(srv.alias))
    end
    local passes = fixture.registration_passes(gd.rw)

    drop_surface(gd.rw)
    local deadline = fiber.time() + 3
    while fiber.time() < deadline do
        t.assert(not surface_state(gd.rw),
                 'the role must not rebuild a surface while the instance stays read-write')
        fiber.sleep(0.1)
    end
    t.assert_equals(fixture.registration_passes(gd.rw), passes,
                    'no registration pass may run between read-write entries')
    fixture.wait_until(function()
        return not surface_state(gd.standby)
    end, 'the drop to reach the standby')

    -- Putting the surface back is an explicit act: the same
    -- registration pass the config applier runs on a read-write
    -- instance. The follower gets it by replication.
    t.assert(gd.rw:eval('return pcall(require("roles.dlm").apply)'),
             'the registration pass must not raise')
    fixture.wait_until(function()
        return surface_state(gd.rw) and surface_state(gd.standby)
    end, 'the surface to come back on both instances')
end

-- test_surface_is_registered_after_promotion checks the deferral end
-- to end: the space and both stored procedures are dropped on the
-- master, the follower sees the drop because nothing rebuilds it, and
-- after the master dies the promoted follower registers the surface
-- from its box.status delivery rather than from a startup pass it did
-- not run.
function gd.test_surface_is_registered_after_promotion()
    for _, srv in ipairs({gd.rw, gd.standby}) do
        fixture.wait_until(function()
            return surface_state(srv)
        end, ('%s to hold the surface before the drop'):format(srv.alias))
    end

    drop_surface(gd.rw)
    fixture.wait_until(function()
        return not surface_state(gd.standby)
    end, 'the drop to reach the standby')

    -- SIGKILL, not a graceful stop: the point is a master that dies
    -- without writing anything else, so anything the follower shows
    -- afterwards can only be its own doing.
    gd.rw.process:kill(9)
    fixture.wait_until(function()
        return gd.standby:eval('return box.info.ro') == false
    end, 'the follower to win the election', 30)

    fixture.wait_until(function()
        return surface_state(gd.standby)
    end, 'the promoted follower to register the surface', 30)

    -- The registration has to be attributable to the delivery, not to
    -- a schema write: the new master logged its registration line, and
    -- that line appeared after the promotion, not before it. The log
    -- file lags behind the writes by milliseconds, so poll.
    fixture.wait_until(function()
        return gd.standby:grep_log('dlm role applied on the RW instance',
                                   math.huge) ~= nil
    end, 'the deferred registration to log the applied line', 30)
    t.assert_equals(gd.standby:grep_log('Error applying role', math.huge),
                    nil, 'the watcher path must not raise through the core')

    -- The surface works again on the new master: a superuser CALL
    -- acquires and releases through the freshly registered functions.
    local res = gd.standby.net_box:call(ACQUIRE, {'deferred', TTL, {token = 'T1'}})
    t.assert_equals(res.token, 'T1')
    gd.standby.net_box:call(RELEASE, {'deferred', 'T1'})
end
