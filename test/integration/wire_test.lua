-- Integration tests for what a CALLing client sees: results, stored
-- rows, and error type/code shapes over IPROTO. The suite boots a
-- real elected two-instance replicaset with the role active and
-- drives it through net.box only; instance state is read through the
-- admin console, never through the module under test.
local t = require('luatest')
local fiber = require('fiber')
local fio = require('fio')
local net_box = require('net.box')
local cbuilder = require('luatest.cbuilder')
local cluster = require('luatest.cluster')

local g = t.group('dlm_wire')
local gf = t.group('dlm_failover')
local gl = t.group('dlm_lone_instance')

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

-- The repository root comes from this file's path, not from the cwd.
local this_file = debug.getinfo(1, 'S').source:sub(2)
if this_file:sub(1, 1) ~= '/' then
    this_file = fio.cwd() .. '/' .. this_file
end
local repo_root = this_file:match('^(.*)/test/integration/.*$')
if repo_root == nil then
    error(('cannot find repository root from %s'):format(this_file))
end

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

local function fresh_dir(name)
    local dir = fio.pathjoin(repo_root, 'tmp', name)
    if fio.path.exists(dir) then
        fio.rmtree(dir)
    end
    fio.mktree(dir)
    return dir
end

local function start_cluster(name, cfg)
    local dir = fresh_dir(name)
    local c = cluster:new(cfg, {setsearchroot = false},
        {dir = dir, auto_cleanup = false})
    c:start()
    return c
end

local function stop_cluster(c)
    if c ~= nil then
        pcall(c.stop, c)
    end
end

local function wait_until(fn, what, timeout)
    local deadline = fiber.time() + (timeout or 30)
    local last
    while true do
        local ok, res = pcall(fn)
        if ok and res then
            return
        end
        last = ok and 'returned false' or tostring(res):gsub('%s+', ' ')
        if fiber.time() >= deadline then
            error(('timed out waiting for %s (last: %s)')
                      :format(what, last or 'never ran'), 0)
        end
        fiber.sleep(0.1)
    end
end

local function find_rw(c, names)
    local found
    wait_until(function()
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

-- fetch_schema stays off: a granted user still cannot read _space or
-- _vspace, and net.box resolves space names inside the request, so a
-- denied select is the server's denial, not a client-side cache miss.
local function connect(srv, user, password)
    local uri = srv.net_box_uri
    t.assert_type(uri, 'string', 'luatest must know the listen URI')
    local deadline = fiber.time() + 15
    while true do
        local cn = net_box.new(uri, {user = user, password = password,
                                     fetch_schema = false})
        if cn:ping() then
            return cn
        end
        cn:close()
        if fiber.time() >= deadline then
            error(('cannot connect to %s as %s: %s')
                      :format(srv.alias, user, tostring(cn.error)), 0)
        end
        fiber.sleep(0.2)
    end
end

local function assert_wire_error(err, kind_type, kind_code)
    t.assert_type(err, 'cdata', 'net.box must hand back a box.error')
    t.assert_equals(err.type, kind_type)
    t.assert_equals(err.code, kind_code)
end

-- call_error asserts the raised type/code and hands the error back so
-- a test can look at the message too.
local function call_error(cn, name, args, kind_type, kind_code)
    local ok, err = pcall(cn.call, cn, name, args)
    t.assert(not ok, ('CALL %s must fail'):format(name))
    assert_wire_error(err, kind_type, kind_code)
    return err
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
    g.cluster = start_cluster('wire_cluster', storage_config({voter = true}))
    g.m1, g.m2 = g.cluster.m1, g.cluster.m2
    g.rw = find_rw(g.cluster, {'m1', 'm2'})
    g.follower = (g.rw == g.m1) and g.m2 or g.m1
    g.caller = connect(g.rw, CALLER, CALLER_PASSWORD)
    g.stranger = connect(g.rw, STRANGER, STRANGER_PASSWORD)
    g.admin = connect(g.rw, ADMIN, ADMIN_PASSWORD)
end)

g.after_all(function()
    for _, cn in ipairs({g.caller, g.stranger, g.admin}) do
        if cn ~= nil then
            pcall(cn.close, cn)
        end
    end
    g.caller, g.stranger, g.admin = nil, nil, nil
    stop_cluster(g.cluster)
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

-- test_no_global_table_on_either_instance checks that the module
-- surface never leaks a global that a CALL could use to bypass the
-- stored procedures.
function g.test_no_global_table_on_either_instance()
    for _, srv in ipairs({g.m1, g.m2}) do
        t.assert_equals(srv:eval('return rawget(_G, "dlm") == nil'), true,
                        ('%s: no global dlm table'):format(srv.alias))
    end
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
    t.assert_equals(g.caller:call(ACQUIRE, {'second-pass', TTL, 'T1'}).token,
                    'T1', 'the CALLer keeps its grants across a second pass')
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
        local res = dlm.acquire('in-process', 30, nil)
        local ok, err = pcall(dlm.acquire, 'in-process', 30, 'intruder')
        return {token = res.token,
                conflict = ok and 'acquire succeeded' or err.type,
                code = ok and 0 or err.code}
    ]])
    t.assert_equals(#minted.token, 36,
                    'the in-process path mints a token of the same shape')
    t.assert_equals(minted.conflict, 'IN_USE')
    t.assert_equals(minted.code, 2)
    call_error(g.caller, ACQUIRE, {'in-process', TTL, 'wire-token'}, 'IN_USE', 2)
    t.assert_equals(row_of(g.rw, 'in-process').token, minted.token,
                    'the wire reads the row the module wrote')
    t.assert(g.caller:call(RELEASE, {'in-process', minted.token}) == nil,
             'the wire releases a token minted in process')

    g.caller:call(ACQUIRE, {'wire-first', TTL, 'wire-token'})
    local released = g.rw:eval([[
        local dlm = require('dlm')
        local ok, err = pcall(dlm.acquire, 'wire-first', 30, 'other')
        local done = {pcall(dlm.release, 'wire-first', 'wire-token')}
        return {conflict = ok and 'acquire succeeded' or err.type,
                release_ok = done[1], result = done[2]}
    ]])
    t.assert_equals(released.conflict, 'IN_USE',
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
    local res = g.caller:call(ACQUIRE, {'minty', TTL, box.NULL})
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
    local res = g.caller:call(ACQUIRE, {'adopt', TTL, 'MY-OWN-TOKEN'})
    t.assert_equals(res.token, 'MY-OWN-TOKEN')
    t.assert_equals(row_of(g.rw, 'adopt').token, 'MY-OWN-TOKEN')
    g.caller:call(RELEASE, {'adopt', 'MY-OWN-TOKEN'})
end

-- test_acquire_foreign_token_reports_in_use checks the conflict: the
-- second holder is refused at once and the row is left alone.
function g.test_acquire_foreign_token_reports_in_use()
    t.assert_equals(g.caller:call(ACQUIRE, {'held', TTL, 'T1'}).token, 'T1')
    local err = call_error(g.caller, ACQUIRE, {'held', TTL, 'T2'}, 'IN_USE', 2)
    t.assert(err.message:find('held') ~= nil,
             ('the message names the lock: %s'):format(err.message))
    t.assert_equals(row_of(g.rw, 'held').token, 'T1', 'the holder keeps the row')
    g.caller:call(RELEASE, {'held', 'T1'})
end

-- test_acquire_nil_token_on_held_lock_reports_in_use checks that a
-- nil token never matches: it conflicts like any foreign token.
function g.test_acquire_nil_token_on_held_lock_reports_in_use()
    t.assert_equals(g.caller:call(ACQUIRE, {'nilheld', TTL, 'T1'}).token, 'T1')
    call_error(g.caller, ACQUIRE, {'nilheld', TTL, box.NULL}, 'IN_USE', 2)
    t.assert_equals(row_of(g.rw, 'nilheld').token, 'T1')
    g.caller:call(RELEASE, {'nilheld', 'T1'})
end

-- test_acquire_refresh_converges_on_the_same_token checks that the
-- same token re-acquiring its own lock never conflicts and never
-- mints a second token.
function g.test_acquire_refresh_converges_on_the_same_token()
    t.assert_equals(g.caller:call(ACQUIRE, {'refresh', TTL, 'T1'}).token, 'T1')
    local again = g.caller:call(ACQUIRE, {'refresh', TTL, 'T1'})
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
    g.caller:call(ACQUIRE, {'lease', TTL, 'T1'})
    local before = row_of(g.rw, 'lease')
    fiber.sleep(0.5)
    g.caller:call(ACQUIRE, {'lease', TTL, 'T1'})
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
    g.caller:call(ACQUIRE, {'gone', TTL, 'T1'})
    local res = g.caller:call(RELEASE, {'gone', 'T1'})
    t.assert(res == nil, 'a released lock must return nothing')
    t.assert_equals(row_of(g.rw, 'gone'), nil, 'the row is deleted')
end

-- test_release_unknown_lock_reports_not_found checks that releasing
-- what nobody holds is NOT_FOUND whichever token is presented, and
-- that release creates nothing.
function g.test_release_unknown_lock_reports_not_found()
    call_error(g.caller, RELEASE, {'never-taken', 'T1'}, 'NOT_FOUND', 3)
    call_error(g.caller, RELEASE, {'never-taken', 'OTHER'}, 'NOT_FOUND', 3)
    t.assert_equals(row_of(g.rw, 'never-taken'), nil)
end

-- test_release_expired_lock_reports_not_found checks the real-time
-- expiry path: a dead lock answers NOT_FOUND to its own former
-- holder, and the stale row stays for whoever re-acquires it.
function g.test_release_expired_lock_reports_not_found()
    local res = g.caller:call(ACQUIRE, {'shortlived', 2, 'T1'})
    t.assert_equals(res.token, 'T1')
    fiber.sleep(3)
    local err = call_error(g.caller, RELEASE, {'shortlived', 'T1'},
                           'NOT_FOUND', 3)
    t.assert(err.message:find('expired') ~= nil,
             ('the message must say why: %s'):format(err.message))
    t.assert_equals(row_of(g.rw, 'shortlived').token, 'T1',
                    'no janitor: the dead row is left in place')
    local res2 = g.caller:call(ACQUIRE, {'shortlived', TTL, 'T2'})
    t.assert_equals(res2.token, 'T2', 'the expired name is free to take')
    g.caller:call(RELEASE, {'shortlived', 'T2'})
end

-- test_acquire_takes_over_an_expired_lock checks the same takeover
-- with an artificial old clock value instead of waiting: the token of
-- a dead lock is not honoured.
function g.test_acquire_takes_over_an_expired_lock()
    g.caller:call(ACQUIRE, {'dead', TTL, 'T1'})
    g.rw:eval([[
        box.space.dlm_locks:put({'dead', 'T1', 1, 1})
    ]])
    t.assert_equals(row_of(g.rw, 'dead').token, 'T1',
                    'the dead row is still in the space')
    local res = g.caller:call(ACQUIRE, {'dead', TTL, 'T2'})
    t.assert_equals(res.token, 'T2', 'the expired name is taken over')
    t.assert_equals(row_of(g.rw, 'dead').token, 'T2')
    g.caller:call(RELEASE, {'dead', 'T2'})
end

-- test_release_superseded_token_reports_stale_token checks that the
-- old holder is fenced out after a takeover.
function g.test_release_superseded_token_reports_stale_token()
    g.caller:call(ACQUIRE, {'superseded', TTL, 'T2'})
    local err = call_error(g.caller, RELEASE, {'superseded', 'T1'},
                           'STALE_TOKEN', 4)
    t.assert(err.message:find('superseded') ~= nil,
             ('the message names the lock: %s'):format(err.message))
    t.assert_equals(row_of(g.rw, 'superseded').token, 'T2',
                    'the failed release leaves the new holder alone')
    g.caller:call(RELEASE, {'superseded', 'T2'})
end

-- test_argument_errors_report_over_the_wire checks the validation
-- bounds through CALL: name, token, ttl and arity are all refused
-- before any row is touched, and ttl has no default and no upper
-- bound.
function g.test_argument_errors_report_over_the_wire()
    local bad = {
        {ACQUIRE, {'', TTL, 'T1'}},
        {ACQUIRE, {LONG_NAME, TTL, 'T1'}},
        {ACQUIRE, {'arity1'}},
        {ACQUIRE, {'arity4', TTL, 'T1', 'extra'}},
        {ACQUIRE, {'badtoken', TTL, ''}},
        {ACQUIRE, {'badtoken', TTL, LONG_TOKEN}},
        {ACQUIRE, {'badttl', box.NULL, 'T1'}},   -- The ttl is never optional.
        {ACQUIRE, {'badttl', 0, 'T1'}},
        {ACQUIRE, {'badttl', 30.5, 'T1'}},
        {ACQUIRE, {'badttl', 'thirty', 'T1'}},
        {ACQUIRE, {'badtoken', TTL, 7}},
        {RELEASE, {'arity1'}},
        {RELEASE, {'arity3', 'T1', 'extra'}},
        {RELEASE, {'badtoken', LONG_TOKEN}},
    }
    for _, probe in ipairs(bad) do
        call_error(g.caller, probe[1], probe[2], 'ILLEGAL_PARAMS', 1)
    end
    t.assert_equals(row_of(g.rw, 'arity1'), nil, 'nothing was written')
    t.assert_equals(row_of(g.rw, 'badttl'), nil)
    t.assert_equals(row_of(g.rw, 'badtoken'), nil)

    g.caller:call(ACQUIRE, {MAX_NAME, TTL, MAX_TOKEN})
    g.caller:call(RELEASE, {MAX_NAME, MAX_TOKEN})
    -- A long lease is taken as asked: nothing is clamped here.
    g.caller:call(ACQUIRE, {'longttl', 30 * 24 * 3600, 'T1'})
    g.caller:call(RELEASE, {'longttl', 'T1'})
end

-- test_typed_errors_survive_the_wire checks that every kind arrives
-- with its type and code intact through IPROTO.
function g.test_typed_errors_survive_the_wire()
    g.caller:call(ACQUIRE, {'typed', TTL, 'T1'})
    local probes = {
        {'IN_USE', 2, ACQUIRE, {'typed', TTL, 'T2'}},
        {'NOT_FOUND', 3, RELEASE, {'absent-typed', 'T1'}},
        {'STALE_TOKEN', 4, RELEASE, {'typed', 'T2'}},
        {'ILLEGAL_PARAMS', 1, ACQUIRE, {'typed', 0, 'T1'}},
        {'ILLEGAL_PARAMS', 1, RELEASE, {'typed'}},
    }
    for _, probe in ipairs(probes) do
        local kind_type, kind_code, name, args = probe[1], probe[2],
                                                 probe[3], probe[4]
        local err = call_error(g.caller, name, args, kind_type, kind_code)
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
        local err = call_error(g.admin, name, {}, 'ClientError', 33)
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
    g.caller:call(ACQUIRE, {'fenced', TTL, 'T1'})
    for _, probe in ipairs({
        {ACQUIRE, {'fenced', TTL, 'T9'}},
        {RELEASE, {'fenced', 'T1'}},
    }) do
        local err = call_error(g.stranger, probe[1], probe[2],
                               'AccessDeniedError', 42)
        t.assert(err.message:find('Execute access to function') ~= nil,
                 ('the core denial is expected, got: %s'):format(err.message))
    end
    local err = call_error(g.caller, 'dlm.acquireX', {},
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
    g.caller:call(ACQUIRE, {'setuid', TTL, 'T1'})
    local ok, read_err = pcall(function()
        return g.caller.space.dlm_locks:select{}
    end)
    t.assert(not ok, 'a CALL grant must not read dlm_locks directly')
    assert_wire_error(read_err, 'AccessDeniedError', 42)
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
    call_error(g.caller, ACQUIRE, {'gap', TTL, 'T1'}, 'NOT_INITIALIZED', 5)
    call_error(g.caller, RELEASE, {'gap', 'T1'}, 'NOT_INITIALIZED', 5)
    for _, srv in ipairs({g.m1, g.m2}) do
        t.assert_equals(srv:eval([[
            return box.space.dlm_locks == nil
                and box.func['dlm.acquire'] ~= nil
                and box.func['dlm.release'] ~= nil
        ]]), true, ('%s: free drops the space only'):format(srv.alias))
    end
    g.rw:eval('require("dlm").init()')
    g.caller:call(ACQUIRE, {'gap', TTL, 'T1'})
    g.caller:call(RELEASE, {'gap', 'T1'})
end

-- test_free_and_init_are_idempotent checks that repeated passes of
-- both leave a working surface.
function g.test_free_and_init_are_idempotent()
    g.rw:eval('require("dlm").free(); require("dlm").init()')
    g.rw:eval('require("dlm").free(); require("dlm").init()')
    t.assert_equals(g.caller:call(ACQUIRE, {'cycles', TTL, 'T1'}).token, 'T1')
    g.caller:call(RELEASE, {'cycles', 'T1'})
end

-- test_follower_refuses_writes_at_the_procedure checks that a CALL
-- on the follower reaches the function and dies on the core
-- read-only error, without leaving a row on the leader.
function g.test_follower_refuses_writes_at_the_procedure()
    local cn = connect(g.follower, CALLER, CALLER_PASSWORD)
    local err = call_error(cn, ACQUIRE, {'roproc', TTL, 'T1'},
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
    t.assert_equals(verdicts, 'true/READ_ONLY/6 true/READ_ONLY/6')
end

-- The failover suite runs its own cluster without a voter: either
-- instance may lead and the survivor must be able to win.
gf.before_all(function()
    gf.cluster = start_cluster('failover_cluster', storage_config())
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
    stop_cluster(gf.cluster)
    gf.cluster = nil
end)

-- test_failover_keeps_the_lock_table checks that after the leader
-- dies the survivor serves the same rows and the same tokens, and
-- new writes complete there.
function gf.test_failover_keeps_the_lock_table()
    local cn = connect(gf.rw, CALLER, CALLER_PASSWORD)
    t.assert_equals(cn:call(ACQUIRE, {'carry', 3600, 'T1'}).token, 'T1')
    cn:close()

    wait_until(function()
        return gf.standby:eval(
            'return box.space.dlm_locks:get{"carry"} ~= nil')
    end, 'the row to reach the standby')

    gf.rw:stop()
    wait_until(function()
        return gf.standby:eval('return box.info.ro') == false
    end, ('%s to win the election'):format(gf.standby.alias), 30)
    t.assert_equals(gf.standby:grep_log('Error applying role', math.huge), nil,
                    'the survivor must not have re-registered anything')

    local cn2 = connect(gf.standby, CALLER, CALLER_PASSWORD)
    local row = cn2:call(ACQUIRE, {'carry', 3600, 'T1'})
    t.assert_equals(row.token, 'T1', 'the token still fences on the new leader')
    call_error(cn2, ACQUIRE, {'carry', 3600, 'T2'}, 'IN_USE', 2)
    local res = cn2:call(ACQUIRE, {'fresh-after-failover', 3600, box.NULL})
    t.assert_equals(#res.token, 36, 'minting works on the new leader')
    t.assert(cn2:call(RELEASE, {'carry', 'T1'}) == nil)
    cn2:call(RELEASE, {'fresh-after-failover', res.token})
    cn2:close()
end

-- The lone-instance suite is the negative control for is_sync: with
-- no election there is no queue owner, so writes must never commit.
gl.before_all(function()
    gl.cluster = start_cluster('lone_instance', cbuilder:new()
        :add_instance('solo', {roles = {ROLE}, database = {mode = 'rw'}})
        :config())
end)

gl.after_all(function()
    stop_cluster(gl.cluster)
    gl.cluster = nil
end)

-- test_lone_instance_refuses_sync_writes checks that the schema (a
-- _space write) is created but the first is_sync data write fails
-- with ER_SYNC_QUEUE_UNCLAIMED, leaving nothing behind.
function gl.test_lone_instance_refuses_sync_writes()
    local solo = gl.cluster.solo
    t.assert_equals(solo:eval([[
        return box.space.dlm_locks ~= nil and box.func['dlm.acquire'] ~= nil
    ]]), true, 'the lone instance still registers the surface')
    t.assert_equals(solo:eval([[
        return box.space._vspace.index.name:get{'dlm_locks'}[6].is_sync
    ]]), true, 'the space is declared sync even here')

    local err = call_error(solo.net_box, ACQUIRE, {'lonely', TTL, 'T1'},
                           'ClientError', 227)
    t.assert(err.message:find('synchronous transaction queue') ~= nil,
             ('the unclaimed-queue error is expected, got: %s')
             :format(err.message))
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

-- registration_passes counts the role's registration lines in an
-- instance log. One line per pass makes a pass the role had no reason
-- to run visible even when the schema already looked right.
local function registration_passes(srv)
    local count = 0
    local file = assert(io.open(srv.log_file, 'r'))
    for line in file:lines() do
        if line:find('dlm role applied on the RW instance', 1, true) then
            count = count + 1
        end
    end
    assert(file:close())
    return count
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
    gd.cluster = start_cluster('deferred_registration', storage_config())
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
    stop_cluster(gd.cluster)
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
        wait_until(function()
            return surface_state(srv)
        end, ('%s to hold the surface registered at boot'):format(srv.alias))
    end
    local passes = registration_passes(gd.rw)

    drop_surface(gd.rw)
    local deadline = fiber.time() + 3
    while fiber.time() < deadline do
        t.assert(not surface_state(gd.rw),
                 'the role must not rebuild a surface while the instance stays read-write')
        fiber.sleep(0.1)
    end
    t.assert_equals(registration_passes(gd.rw), passes,
                    'no registration pass may run between read-write entries')
    wait_until(function()
        return not surface_state(gd.standby)
    end, 'the drop to reach the standby')

    -- Putting the surface back is an explicit act: the same
    -- registration pass the config applier runs on a read-write
    -- instance. The follower gets it by replication.
    t.assert(gd.rw:eval('return pcall(require("roles.dlm").apply)'),
             'the registration pass must not raise')
    wait_until(function()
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
        wait_until(function()
            return surface_state(srv)
        end, ('%s to hold the surface before the drop'):format(srv.alias))
    end

    drop_surface(gd.rw)
    wait_until(function()
        return not surface_state(gd.standby)
    end, 'the drop to reach the standby')

    -- SIGKILL, not a graceful stop: the point is a master that dies
    -- without writing anything else, so anything the follower shows
    -- afterwards can only be its own doing.
    gd.rw.process:kill(9)
    wait_until(function()
        return gd.standby:eval('return box.info.ro') == false
    end, 'the follower to win the election', 30)

    wait_until(function()
        return surface_state(gd.standby)
    end, 'the promoted follower to register the surface', 30)

    -- The registration has to be attributable to the delivery, not to
    -- a schema write: the new master logged its registration line, and
    -- that line appeared after the promotion, not before it. The log
    -- file lags behind the writes by milliseconds, so poll.
    wait_until(function()
        return gd.standby:grep_log('dlm role applied on the RW instance',
                                   math.huge) ~= nil
    end, 'the deferred registration to log the applied line', 30)
    t.assert_equals(gd.standby:grep_log('Error applying role', math.huge),
                    nil, 'the watcher path must not raise through the core')

    -- The surface works again on the new master: a superuser CALL
    -- acquires and releases through the freshly registered functions.
    local res = gd.standby.net_box:call(ACQUIRE, {'deferred', TTL, 'T1'})
    t.assert_equals(res.token, 'T1')
    gd.standby.net_box:call(RELEASE, {'deferred', 'T1'})
end
