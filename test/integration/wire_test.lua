--- The IPROTO surface: every verdict, token, lease, patience and access
--- rule a CALLing client sees, driven over net.box against a real elected
--- replicaset. Lock state is read only through the published answers that
--- already exist for it: the fencing verdicts of `acquire` and `release`,
--- and the `dlm_locks_stored` gauge.
local t = require('luatest')
local fiber = require('fiber')
local cbuilder = require('luatest.cbuilder')

local fixture = require('test.integration.cluster_fixture')
local errors = require('dlm.errors')

local g = t.group('dlm_wire')
local gf = t.group('dlm_wire_failover')
local gd = t.group('dlm_deferred_registration')

local ACQUIRE = 'dlm.acquire'
local RELEASE = 'dlm.release'
local ROLE = 'roles.dlm'
local TTL = 30

local MAX_NAME = string.rep('n', 255)
local MAX_TOKEN = string.rep('t', 255)

-- CALLER holds EXECUTE on the two stored procedures through the cluster
-- config, never through the module: the service creates no users, roles or
-- grants. STRANGER holds nothing, and `client` is the harness superuser.
local CALLER = 'dlm_caller'
local CALLER_PASSWORD = 'callerpw'
local STRANGER = 'dlm_stranger'
local STRANGER_PASSWORD = 'strangerpw'
local ADMIN = 'client'
local ADMIN_PASSWORD = 'secret'

-- ANSWERED_AT_ONCE bounds a no-wait answer to about one round trip.
-- WAKE_SLACK is the room one poll tick of the waiting loop gets on a loaded
-- runner, so it is how far an answer meant to land on an instant may land
-- from it, in either direction.
local ANSWERED_AT_ONCE = 0.5
local WAKE_SLACK = 0.6

-- The patience the waiting pins carry and the lease a takeover pin waits
-- out: every band that measures an answer reaching its own deadline or a
-- lease dying is derived from these, so a patience and the band it implies
-- are one number.
local LONG_PATIENCE = 5
local SHORT_PATIENCE = 1
local DYING_LEASE = 2

-- storage_config builds the two-instance elected replicaset the wire
-- surface is pinned on. election_timeout is small so a failover does not
-- cost seconds, synchro_quorum is 1 because the failover group stops one
-- of the two, and `voter` pins leadership to m1 for the main group.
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
        b:add_instance('m2', {roles = {ROLE}, replication = {election_mode = 'voter'}})
    else
        b:add_instance('m2', {roles = {ROLE}})
    end
    return b:config()
end

-- park_call runs one acquire CALL in its own fiber on its own connection:
-- a waiting CALL blocks, and the test's fiber has to stay free.
local function park_call(srv, args)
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

-- answers_kind runs one CALL and names the answer a test collected, so a
-- race that goes wrong says what it answered.
local function answers_kind(ok, res)
    if ok then
        return res.token
    end
    return tostring(res.type)
end

-- off_deadline_refusals lists the refused race answers that came back
-- outside the deadline their own patience asked for, or with anything else
-- than the published conflict.
local function off_deadline_refusals(refused)
    local off = {}
    for _, out in ipairs(refused) do
        if out.res.type ~= errors.IN_USE.type or out.elapsed < LONG_PATIENCE
           or out.elapsed > LONG_PATIENCE + WAKE_SLACK then
            off[#off + 1] = ('%s after %.3f s'):format(tostring(out.res.type), out.elapsed)
        end
    end
    return off
end

-- blurred_kinds reads collected answers against the published kinds and
-- lists the ones that came through with anything else than both halves, so
-- the case states one expectation about the whole set.
local function blurred_kinds(probed)
    local blurred = {}
    for _, probe in ipairs(probed) do
        local kind = probe.kind
        if not probe.raised or probe.type ~= kind.type or probe.code ~= kind.code
           or probe.base_type ~= 'CustomError' or probe.message == nil then
            blurred[#blurred + 1] = ('%s answered %s/%s'):format(
                kind.type, tostring(probe.type), tostring(probe.code))
        end
    end
    return blurred
end

-- test_the_master_answers_a_call_with_a_grant checks that the elected
-- instance serves a CALL the configuration granted.
function g.test_the_master_answers_a_call_with_a_grant()
    local taken = g.caller:call(ACQUIRE, {'boot-grant', TTL, {token = 'T1'}})
    t.assert_equals(taken.token, 'T1', 'the CALLer is served by the elected instance')
    fixture.release_verdict(g.caller, 'boot-grant', 'T1')
end

-- test_a_follower_answers_the_same_call_with_the_core_read_only_refusal
-- checks that a follower holds the procedure too: the CALL reaches it and
-- dies on the core write refusal rather than on a missing name.
function g.test_a_follower_answers_the_same_call_with_the_core_read_only_refusal()
    local cn = fixture.connect(g.follower, CALLER, CALLER_PASSWORD)
    fixture.call_core_error(cn, ACQUIRE, {'boot-follower', TTL, {token = 'T1'}},
                            'ClientError', 7)
    cn:close()
end

-- test_no_third_dlm_name_is_a_stored_procedure checks that the role
-- registers nothing a client can call beyond the two published names.
function g.test_no_third_dlm_name_is_a_stored_procedure()
    local answers = {}
    for _, name in ipairs({'dlm', 'dlm_acquire', 'dlm.list', 'dlm.acquireX', 'acquire',
                           'dlm.init', 'dlm.free', 'init', 'free'}) do
        local ok, err = pcall(g.admin.call, g.admin, name, {})
        answers[name] = not ok and err.type or 'answered'
    end
    local unexpected = {}
    for name, answer in pairs(answers) do
        if answer ~= 'ClientError' then
            unexpected[#unexpected + 1] = ('%s answered %s'):format(name, answer)
        end
    end
    t.assert_equals(unexpected, {}, 'a name outside the two is the core not-defined answer')
end

-- test_the_role_leaves_no_global_dlm_table checks that neither instance
-- holds a global `dlm` table a client could use to bypass the stored
-- procedures.
function g.test_the_role_leaves_no_global_dlm_table()
    local installed = {}
    for _, srv in ipairs({g.m1, g.m2}) do
        if srv:eval('return rawget(_G, "dlm") ~= nil') then
            installed[#installed + 1] = srv.alias
        end
    end
    t.assert_equals(installed, {}, 'no instance holds a global dlm table')
end

-- test_the_gc_hook_keys_resolve_to_the_exported_hooks checks that both
-- global names the role installs are the published hooks, pointing at the
-- cutter and the collector the library exports.
function g.test_the_gc_hook_keys_resolve_to_the_exported_hooks()
    local wrong = {}
    for _, srv in ipairs({g.m1, g.m2}) do
        if not srv:eval([[
            return rawget(_G, 'dlm.iterate_expired') == require('dlm').iterate_expired
               and rawget(_G, 'dlm.collect_expired') == require('dlm').collect_expired
        ]]) then
            wrong[#wrong + 1] = srv.alias
        end
    end
    t.assert_equals(wrong, {}, 'the hook keys resolve to the exported hooks')
end

-- test_the_gc_cutter_name_answers_a_denial_on_the_wire checks that installing
-- that key adds nothing to the wire surface: a CALLer without a grant on it
-- hears the core denial, not the not-defined answer.
function g.test_the_gc_cutter_name_answers_a_denial_on_the_wire()
    local err = fixture.call_core_error(g.caller, 'dlm.iterate_expired', {'dlm_locks'},
                                        'AccessDeniedError', 42)
    t.assert(err.message:find('is denied') ~= nil,
             ('the cutter name is denied rather than missing: %s'):format(err.message))
end

-- test_the_gc_collector_name_answers_a_denial_on_the_wire checks that the
-- same holds for the second hook key: the collector is a global the task
-- resolves, not a name the wire serves.
function g.test_the_gc_collector_name_answers_a_denial_on_the_wire()
    local err = fixture.call_core_error(g.caller, 'dlm.collect_expired', {'dlm_locks'},
                                        'AccessDeniedError', 42)
    t.assert(err.message:find('is denied') ~= nil,
             ('the collector name is denied rather than missing: %s'):format(err.message))
end

-- test_a_second_registration_pass_leaves_the_caller_served checks that
-- registering again neither replaces the procedures nor touches the grants
-- the configuration declared on them: the CALLer keeps its lease and is
-- served without a config pass in between.
function g.test_a_second_registration_pass_leaves_the_caller_served()
    g.caller:call(ACQUIRE, {'second-pass', TTL, {token = 'T1'}})
    g.rw:eval('require("roles.dlm").apply()')
    t.assert_equals(fixture.acquire_verdict(g.caller, 'second-pass', TTL, {token = 'T1'}), 'T1',
                    'the CALLer keeps its grants and its lease across a second pass')
    t.assert_equals(fixture.release_verdict(g.caller, 'second-pass', 'T1'), 'released',
                    'the lease still answers its own token')
end

-- test_a_wire_call_conflicts_with_an_in_process_holder checks that the
-- module inside an instance and a CALL from outside are one surface over
-- one lock: the wire hears the conflict and can release what the module
-- took.
function g.test_a_wire_call_conflicts_with_an_in_process_holder()
    local minted = g.rw:eval("return require('dlm').acquire('shared-in', 30).token")
    t.assert_equals(#minted, 36, 'the in-process path mints a token of the same shape')
    t.assert_equals(fixture.acquire_verdict(g.caller, 'shared-in', TTL, {token = 'wire'}),
                    errors.IN_USE.type, 'the wire conflicts with the in-process holder')
    t.assert_equals(fixture.release_verdict(g.caller, 'shared-in', minted), 'released',
                    'the wire releases a token the module minted')
end

-- test_an_in_process_call_conflicts_with_a_wire_holder checks that the
-- other direction of the same identity holds: the module refuses a wire
-- holder's name and releases it.
function g.test_an_in_process_call_conflicts_with_a_wire_holder()
    g.caller:call(ACQUIRE, {'shared-wire', TTL, {token = 'wire'}})
    local in_process = g.rw:eval([[
        local dlm = require('dlm')
        local ok, err = pcall(dlm.acquire, 'shared-wire', 30, {token = 'x'})
        return {ok and 'granted' or err.type, tostring(pcall(dlm.release, 'shared-wire', 'wire'))}
    ]])
    t.assert_equals(in_process[1], errors.IN_USE.type,
                    'an in-process acquire conflicts with the wire holder')
    t.assert_equals(in_process[2], 'true', 'the module releases the wire lock')
    t.assert_equals(fixture.acquire_verdict(g.caller, 'shared-wire', TTL, {token = 'again'}),
                    'again', 'the in-process release took the lock away')
    fixture.release_verdict(g.caller, 'shared-wire', 'again')
end

-- ACCEPTED is the argument contract read forwards at the wire level, where
-- a grant is reachable: each row is an argument shape the service accepts.
local ACCEPTED = {
    {name = 'omitted_options',      args = {'grant-omitted', TTL}},
    {name = 'empty_options',        args = {'grant-empty', TTL, {}}},
    {name = 'the_longest_name',     args = {MAX_NAME, TTL, {token = MAX_TOKEN}}},
    {name = 'the_longest_token',    args = {'grant-token', TTL, {token = MAX_TOKEN}}},
    {name = 'the_floor_ttl',        args = {'grant-floor', 1, {token = 'T1'}}},
    {name = 'a_ttl_of_a_day',       args = {'grant-day', 24 * 3600, {token = 'T1'}}},
    {name = 'a_zero_timeout',       args = {'grant-zero', TTL, {token = 'T1', timeout = 0}}},
    {name = 'a_timeout_of_a_day',   args = {'grant-long-wait', TTL, {token = 'T1', timeout = 2 ^ 40}}},
}

-- Each row of ACCEPTED is one test: test_the_wire_grants_<row> checks that
-- the shape is served and answers its own token.
for _, c in ipairs(ACCEPTED) do
    g['test_the_wire_grants_' .. c.name] = function()
        local taken = g.caller:call(ACQUIRE, c.args)
        t.assert_type(taken.token, 'string', 'an accepted shape grants a lock')
        fixture.release_verdict(g.caller, c.args[1], taken.token)
    end
end

-- test_an_acquire_mints_a_uuid_token checks that a minted token is a
-- 36-byte uuid and the only key the answer carries.
function g.test_an_acquire_mints_a_uuid_token()
    local taken = g.caller:call(ACQUIRE, {'minted', TTL})
    t.assert_equals(#taken.token, 36, 'a minted token is a uuid string')
    t.assert(taken.token:match('^[%x]+-[%x]+-[%x]+-[%x]+-[%x]+$') ~= nil,
             'a minted token reads as a uuid')
    t.assert_equals(next(taken, 'token'), nil, 'a grant answers one key')
    fixture.release_verdict(g.caller, 'minted', taken.token)
end

-- test_the_wire_adopts_a_supplied_token checks that a caller token travels
-- unchanged and fences from then on.
function g.test_the_wire_adopts_a_supplied_token()
    local taken = g.caller:call(ACQUIRE, {'adopted', TTL, {token = 'MY-OWN'}})
    t.assert_equals(taken.token, 'MY-OWN', 'the supplied token comes back verbatim')
    t.assert_equals(fixture.release_verdict(g.caller, 'adopted', 'MY-OWN'), 'released',
                    'the supplied token fences the lock')
end

-- test_a_foreign_token_is_answered_in_use checks that the conflict refuses
-- the second caller at once and leaves the holder its lease.
function g.test_a_foreign_token_is_answered_in_use()
    g.caller:call(ACQUIRE, {'conflict', TTL, {token = 'T1'}})
    local err = fixture.call_error(g.caller, ACQUIRE, {'conflict', TTL, {token = 'T2'}},
                                   errors.IN_USE.type, errors.IN_USE.code)
    t.assert(err.message:find('conflict') ~= nil,
             ('the answer names the lock: %s'):format(err.message))
    t.assert_equals(fixture.acquire_verdict(g.caller, 'conflict', TTL, {token = 'T1'}), 'T1',
                    'the holder keeps the lease it was refused over')
    fixture.release_verdict(g.caller, 'conflict', 'T1')
end

-- test_a_missing_token_on_a_held_lock_is_answered_in_use checks that
-- presenting no token never matches a held lease.
function g.test_a_missing_token_on_a_held_lock_is_answered_in_use()
    g.caller:call(ACQUIRE, {'no-token', TTL, {token = 'T1'}})
    t.assert_equals(fixture.acquire_verdict(g.caller, 'no-token', TTL), errors.IN_USE.type,
                    'a CALL that carries no token conflicts like any foreign one')
    fixture.release_verdict(g.caller, 'no-token', 'T1')
end

-- test_a_held_lease_refreshes_on_its_own_token checks that re-acquiring with
-- the carried token never conflicts, never forks a second row and never
-- mints a second token.
function g.test_a_held_lease_refreshes_on_its_own_token()
    g.caller:call(ACQUIRE, {'refreshed', TTL, {token = 'T1'}})
    t.assert_equals(fixture.acquire_verdict(g.caller, 'refreshed', TTL, {token = 'T1'}), 'T1',
                    'the carried token refreshes instead of conflicting')
    t.assert_equals(fixture.gauge_value(g.rw, 'dlm_locks_stored'), 1,
                    'a refresh does not fork a second row')
    fixture.release_verdict(g.caller, 'refreshed', 'T1')
end

-- test_a_refresh_moves_the_lease_past_its_expiry checks that the refresh
-- arithmetic reaches a caller: after the original expiry has passed the
-- name is still held.
function g.test_a_refresh_moves_the_lease_past_its_expiry()
    g.caller:call(ACQUIRE, {'moved', 1, {token = 'T1'}})
    fiber.sleep(0.5)
    t.assert_equals(fixture.acquire_verdict(g.caller, 'moved', TTL, {token = 'T1'}), 'T1',
                    'the refresh is granted')
    fiber.sleep(1)
    t.assert_equals(fixture.acquire_verdict(g.caller, 'moved', TTL, {token = 'x'}),
                    errors.IN_USE.type,
                    'the refreshed lease outlives the expiry it replaced')
    fixture.release_verdict(g.caller, 'moved', 'T1')
end

-- test_a_release_returns_nothing checks that the success shape on the wire
-- is nothing at all, which is how net.box decodes a nil procedure result.
function g.test_a_release_returns_nothing()
    g.caller:call(ACQUIRE, {'released', TTL, {token = 'T1'}})
    t.assert(g.caller:call(RELEASE, {'released', 'T1'}) == nil,
             'a release answers nothing')
    t.assert_equals(fixture.release_verdict(g.caller, 'released', 'T1'), errors.NOT_FOUND.type,
                    'the name is gone behind the release')
end

-- test_a_release_of_an_unheld_name_is_answered_not_found checks that
-- releasing what nobody holds is refused whichever token is carried, and
-- that the refusal created nothing.
function g.test_a_release_of_an_unheld_name_is_answered_not_found()
    t.assert_equals(fixture.release_verdict(g.caller, 'never-taken', 'T1'),
                    errors.NOT_FOUND.type, 'an unheld name is not found')
    t.assert_equals(fixture.release_verdict(g.caller, 'never-taken', 'OTHER'),
                    errors.NOT_FOUND.type, 'no token matches an unheld name')
    t.assert_equals(fixture.acquire_verdict(g.caller, 'never-taken', TTL, {token = 'T1'}), 'T1',
                    'the refusals left the name free')
    fixture.release_verdict(g.caller, 'never-taken', 'T1')
end

-- test_a_release_after_the_lease_died_is_answered_not_found checks that a
-- dead lease answers its former holder nothing and the answer says why.
function g.test_a_release_after_the_lease_died_is_answered_not_found()
    g.caller:call(ACQUIRE, {'died', 1, {token = 'T1'}})
    fiber.sleep(2)
    local err = fixture.call_error(g.caller, RELEASE, {'died', 'T1'},
                                   errors.NOT_FOUND.type, errors.NOT_FOUND.code)
    t.assert(err.message:find('expired') ~= nil, ('the answer says why: %s'):format(err.message))
    t.assert_equals(fixture.acquire_verdict(g.caller, 'died', TTL, {token = 'T2'}), 'T2',
                    'the expired name is free to take')
    fixture.release_verdict(g.caller, 'died', 'T2')
end

-- test_an_expired_lease_is_taken_over checks that the token of a dead lease
-- is not honoured: the takeover mints a fresh one and the old holder is
-- fenced out afterwards.
function g.test_an_expired_lease_is_taken_over()
    local dead = g.caller:call(ACQUIRE, {'takeover', 1, {token = 'T1'}})
    fiber.sleep(2)
    local fresh = g.caller:call(ACQUIRE, {'takeover', TTL, {token = 'T2'}})
    t.assert(fresh.token ~= dead.token, 'the takeover carries its own token')
    t.assert_equals(fixture.release_verdict(g.caller, 'takeover', 'T1'),
                    errors.STALE_TOKEN.type, 'the superseded holder is fenced out')
    fixture.release_verdict(g.caller, 'takeover', 'T2')
end

-- test_a_superseded_token_is_answered_stale_token checks that a failed
-- release leaves the new holder alone.
function g.test_a_superseded_token_is_answered_stale_token()
    g.caller:call(ACQUIRE, {'superseded', TTL, {token = 'T2'}})
    local err = fixture.call_error(g.caller, RELEASE, {'superseded', 'T1'},
                                   errors.STALE_TOKEN.type, errors.STALE_TOKEN.code)
    t.assert(err.message:find('superseded') ~= nil, ('the answer names the lock: %s'):format(err.message))
    t.assert_equals(fixture.release_verdict(g.caller, 'superseded', 'T2'), 'released',
                    'the new holder is untouched by the fenced release')
end

-- The published kinds driven where each of them happens.
local KIND_PROBES = {
    {kind = errors.IN_USE,        name = ACQUIRE, args = {'typed', TTL, {token = 'T2'}}},
    {kind = errors.NOT_FOUND,     name = RELEASE, args = {'absent-typed', 'T1'}},
    {kind = errors.STALE_TOKEN,   name = RELEASE, args = {'typed', 'T2'}},
    {kind = errors.ILLEGAL_PARAMS, name = ACQUIRE, args = {'typed', 0, {token = 'T1'}}},
    {kind = errors.ILLEGAL_PARAMS, name = RELEASE, args = {'typed'}},
}

-- test_the_published_kinds_arrive_with_both_halves_intact checks that every
-- published kind travels over IPROTO with its name, its number, its class
-- and a message intact.
function g.test_the_published_kinds_arrive_with_both_halves_intact()
    g.caller:call(ACQUIRE, {'typed', TTL, {token = 'T1'}})
    local probed = {}
    for _, probe in ipairs(KIND_PROBES) do
        local ok, err = pcall(g.caller.call, g.caller, probe.name, probe.args)
        probed[#probed + 1] = {kind = probe.kind, raised = not ok, type = err.type,
                               code = err.code, base_type = err.base_type, message = err.message}
    end
    t.assert_equals(blurred_kinds(probed), {}, 'every kind arrives as it was published')
    fixture.release_verdict(g.caller, 'typed', 'T1')
end

-- test_a_wire_null_option_is_refused checks that a wire
-- NULL is a value and not an absence, in the options position and inside
-- the options map alike.
function g.test_a_wire_null_option_is_refused()
    t.assert_equals(fixture.acquire_verdict(g.caller, 'null-opts', TTL, box.NULL),
                    errors.ILLEGAL_PARAMS.type, 'a NULL options map is refused')
    t.assert_equals(fixture.acquire_verdict(g.caller, 'null-opts', TTL, {token = box.NULL}),
                    errors.ILLEGAL_PARAMS.type, 'a NULL token is refused')
    t.assert_equals(fixture.acquire_verdict(g.caller, 'null-opts', TTL, {token = 'T1'}), 'T1',
                    'the refusals wrote no lease')
    fixture.release_verdict(g.caller, 'null-opts', 'T1')
end

-- test_an_ungranted_user_is_answered_the_access_denial checks that the grant
-- is checked before anything else, so an account without EXECUTE never
-- reaches a procedure.
function g.test_an_ungranted_user_is_answered_the_access_denial()
    g.caller:call(ACQUIRE, {'fenced', TTL, {token = 'T1'}})
    local answers = {}
    for _, probe in ipairs({{ACQUIRE, {'fenced', TTL, {token = 'T9'}}},
                            {RELEASE, {'fenced', 'T1'}}}) do
        local ok, err = pcall(g.stranger.call, g.stranger, probe[1], probe[2])
        answers[#answers + 1] = not ok and err.type or 'answered'
    end
    t.assert_equals(answers, {'AccessDeniedError', 'AccessDeniedError'},
                    'the core denial comes before any dlm verdict')
    fixture.call_core_error(g.caller, 'dlm.acquireX', {}, 'AccessDeniedError', 42)
    fixture.release_verdict(g.caller, 'fenced', 'T1')
end

-- test_a_granted_caller_is_denied_a_direct_read_of_the_lock_space checks
-- that the grant a CALLer needs is EXECUTE and opens no read of the
-- storage behind the procedures.
function g.test_a_granted_caller_is_denied_a_direct_read_of_the_lock_space()
    g.caller:call(ACQUIRE, {'setuid', TTL, {token = 'T1'}})
    local ok, err = pcall(function()
        return g.caller.space.dlm_locks:select{}
    end)
    t.assert(not ok, 'EXECUTE on a procedure opens no space read')
    fixture.assert_core_error(err, 'AccessDeniedError', 42)
    fixture.release_verdict(g.caller, 'setuid', 'T1')
end

-- test_a_dropped_space_leaves_the_procedures_answering_not_initialized
-- checks that the window an operator opens with dlm.free() leaves the
-- procedures callable and saying what is missing, rather than failing as
-- missing names.
function g.test_a_dropped_space_leaves_the_procedures_answering_not_initialized()
    g.rw:eval('require("dlm").free()')
    t.assert_equals(fixture.acquire_verdict(g.caller, 'gap', TTL, {token = 'T1'}),
                    errors.NOT_INITIALIZED.type, 'a CALL with no space says what is gone')
    t.assert_equals(fixture.release_verdict(g.caller, 'gap', 'T1'), errors.NOT_INITIALIZED.type,
                    'the other procedure answers it too')
    g.rw:eval('require("dlm").init()')
    t.assert_equals(fixture.acquire_verdict(g.caller, 'gap', TTL, {token = 'T1'}), 'T1',
                    'the surface answers again after init')
    fixture.release_verdict(g.caller, 'gap', 'T1')
end

-- test_repeated_management_passes_leave_a_working_surface checks that
-- both management entries are idempotent.
function g.test_repeated_management_passes_leave_a_working_surface()
    g.rw:eval('require("dlm").free(); require("dlm").init()')
    g.rw:eval('require("dlm").free(); require("dlm").init()')
    t.assert_equals(fixture.acquire_verdict(g.caller, 'cycles', TTL, {token = 'T1'}), 'T1',
                    'the surface works after two passes of both')
    t.assert_equals(fixture.release_verdict(g.caller, 'cycles', 'T1'), 'released', 'and releases')
end

-- test_a_follower_reports_read_only_for_both_management_entries checks that the local
-- management entries answer dlm's own read-only kind on a follower, rather
-- than writing or raising a core error.
function g.test_a_follower_reports_read_only_for_both_management_entries()
    local answers = g.follower:eval([[
        local out = {}
        for _, what in ipairs({'init', 'free'}) do
            local ok, err = pcall(require('dlm')[what])
            out[#out + 1] = tostring(ok) .. '/' .. tostring(err and err.type)
        end
        return out
    ]])
    local read_only = 'false/' .. errors.READ_ONLY.type
    t.assert_equals(answers, {read_only, read_only},
                    'both management entries answer the published read-only kind')
end

-- test_a_conflict_without_options_is_answered_at_once checks that a CALL
-- carrying no options map never waits.
function g.test_a_conflict_without_options_is_answered_at_once()
    g.caller:call(ACQUIRE, {'nowait', TTL, {token = 'A'}})
    local out = fixture.timed_call(g.caller, ACQUIRE, {'nowait', TTL})
    t.assert(not out.ok and out.res.type == errors.IN_USE.type, 'a bare conflict is refused')
    t.assert(out.elapsed < ANSWERED_AT_ONCE,
             ('a conflict with no options took %.3f s'):format(out.elapsed))
    fixture.release_verdict(g.caller, 'nowait', 'A')
end

-- test_a_conflict_with_zero_patience_is_answered_at_once checks that a
-- patience of zero means the same as no patience at all.
function g.test_a_conflict_with_zero_patience_is_answered_at_once()
    g.caller:call(ACQUIRE, {'zero-patience', TTL, {token = 'A'}})
    local out = fixture.timed_call(g.caller, ACQUIRE, {'zero-patience', TTL, {timeout = 0}})
    t.assert(not out.ok and out.res.type == errors.IN_USE.type, 'a zero patience is refused')
    t.assert(out.elapsed < ANSWERED_AT_ONCE,
             ('a conflict with timeout 0 took %.3f s'):format(out.elapsed))
    fixture.release_verdict(g.caller, 'zero-patience', 'A')
end

-- test_a_release_wakes_a_waiter checks that a lock let go by hand is taken
-- on the poll-tick scale, not on the lease scale.
function g.test_a_release_wakes_a_waiter()
    g.caller:call(ACQUIRE, {'waited', TTL, {token = 'A'}})
    local w = park_call(g.rw, {'waited', TTL, {token = 'W', timeout = LONG_PATIENCE}})
    fiber.sleep(0.5)
    g.caller:call(RELEASE, {'waited', 'A'})
    local released_at = fiber.time()

    local out = w.join()
    w.cn:close()
    t.assert(out.ok, ('the waiter must be granted, got: %s'):format(answers_kind(out.ok, out.res)))
    t.assert(out.finished - released_at <= WAKE_SLACK,
             ('the waiter woke %.3f s after the release'):format(out.finished - released_at))
    t.assert_equals(fixture.release_verdict(g.caller, 'waited', 'A'), errors.STALE_TOKEN.type,
                    'the woken waiter holds the lock')
    fixture.release_verdict(g.caller, 'waited', 'W')
end

-- test_an_expiry_wakes_a_waiter_without_a_release checks that the death of a
-- lease is the wake-up: the takeover happens at the expiry, not at the
-- waiter's own deadline.
function g.test_an_expiry_wakes_a_waiter_without_a_release()
    local holder = g.caller:call(ACQUIRE, {'dying', DYING_LEASE})
    local w = park_call(g.rw, {'dying', TTL, {token = 'W', timeout = LONG_PATIENCE}})

    local out = w.join()
    w.cn:close()
    t.assert(out.ok, ('the waiter must take the dead lease, got: %s')
                 :format(answers_kind(out.ok, out.res)))
    t.assert(out.elapsed >= DYING_LEASE - WAKE_SLACK and out.elapsed <= DYING_LEASE + WAKE_SLACK,
             ('the takeover woke at the lease, %.3f s in'):format(out.elapsed))
    t.assert_equals(fixture.release_verdict(g.caller, 'dying', holder.token),
                    errors.STALE_TOKEN.type, 'the waiter minted its own token over the dead lease')
    fixture.release_verdict(g.caller, 'dying', 'W')
end

-- test_a_waited_conflict_is_answered_at_its_deadline checks that running out
-- of patience reports the plain conflict at the patience asked for, with the
-- held lease left alone.
function g.test_a_waited_conflict_is_answered_at_its_deadline()
    g.caller:call(ACQUIRE, {'impatient', TTL, {token = 'A'}})
    local out = fixture.timed_call(g.caller, ACQUIRE,
                                   {'impatient', TTL, {token = 'W', timeout = SHORT_PATIENCE}})
    t.assert(not out.ok and out.res.type == errors.IN_USE.type,
             'a caller that waited and lost hears the conflict')
    t.assert(out.elapsed >= SHORT_PATIENCE and out.elapsed <= SHORT_PATIENCE + WAKE_SLACK,
             ('the waited conflict was answered at its deadline, %.3f s'):format(out.elapsed))
    t.assert_equals(fixture.acquire_verdict(g.caller, 'impatient', TTL, {token = 'A'}), 'A',
                    'the waiter wrote nothing')
    fixture.release_verdict(g.caller, 'impatient', 'A')
end

-- test_a_refresh_never_waits checks that a caller is never made to wait
-- behind its own lease, however much patience it carries.
function g.test_a_refresh_never_waits()
    g.caller:call(ACQUIRE, {'selfwait', TTL, {token = 'A'}})
    local out = fixture.timed_call(g.caller, ACQUIRE,
                                   {'selfwait', TTL, {token = 'A', timeout = LONG_PATIENCE}})
    t.assert(out.ok, 'a refresh by the holder is granted')
    t.assert(out.elapsed < ANSWERED_AT_ONCE,
             ('a refresh carrying a long patience took %.3f s'):format(out.elapsed))
    fixture.release_verdict(g.caller, 'selfwait', 'A')
end

-- test_concurrent_waiters_have_one_winner checks that the wait queues
-- nobody: one waiter wins the race and the rest are refused at their own
-- deadlines.
function g.test_concurrent_waiters_have_one_winner()
    g.caller:call(ACQUIRE, {'race', TTL, {token = 'A'}})
    local waiting = {}
    for _, token in ipairs({'W1', 'W2', 'W3'}) do
        waiting[#waiting + 1] = park_call(g.rw, {'race', TTL, {token = token, timeout = LONG_PATIENCE}})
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
    t.assert_equals(#refused, 2, 'the other two are refused')
    t.assert_equals(off_deadline_refusals(refused), {},
                    'a waiter that lost the race is answered at its own deadline')
    fixture.release_verdict(g.caller, 'race', granted[1].res.token)
end

-- test_a_missing_space_ends_a_wait_at_once checks that a waiter is not held
-- by a service whose storage is gone.
function g.test_a_missing_space_ends_a_wait_at_once()
    g.rw:eval('require("dlm").free()')
    local out = fixture.timed_call(g.caller, ACQUIRE,
                                   {'gapwait', TTL, {token = 'W', timeout = LONG_PATIENCE}})
    t.assert(not out.ok and out.res.type == errors.NOT_INITIALIZED.type,
             'a waiter with no space behind it is refused')
    t.assert(out.elapsed < ANSWERED_AT_ONCE,
             ('the refusal came at once, %.3f s'):format(out.elapsed))
    g.rw:eval('require("dlm").init()')
    t.assert_equals(fixture.acquire_verdict(g.caller, 'gapwait', TTL,
                                            {token = 'W', timeout = LONG_PATIENCE}), 'W',
                    'the same CALL is granted once the surface is back')
    fixture.release_verdict(g.caller, 'gapwait', 'W')
end

-- test_a_follower_waits_on_its_own_replicated_copy checks that the wait is
-- local to the instance that got the CALL: it polls the copy it can read,
-- and nothing is routed to the master.
function g.test_a_follower_waits_on_its_own_replicated_copy()
    g.caller:call(ACQUIRE, {'fwaiting', TTL, {token = 'A'}})
    local cn = fixture.connect(g.follower, CALLER, CALLER_PASSWORD)
    fixture.wait_until(function()
        return fixture.acquire_verdict(cn, 'fwaiting', TTL, {token = 'x'}) == errors.IN_USE.type
    end, 'the held lease to reach the follower')

    local out = fixture.timed_call(cn, ACQUIRE,
                                   {'fwaiting', TTL, {token = 'W', timeout = SHORT_PATIENCE}})
    t.assert(not out.ok and out.res.type == errors.IN_USE.type,
             'the follower answers the conflict from its own copy')
    t.assert(out.elapsed >= SHORT_PATIENCE and out.elapsed <= SHORT_PATIENCE + WAKE_SLACK,
             ('the wait ran to the deadline on the replica, %.3f s'):format(out.elapsed))
    t.assert_equals(fixture.acquire_verdict(g.caller, 'fwaiting', TTL, {token = 'A'}), 'A',
                    'the master still answers its holder')
    cn:close()
    fixture.release_verdict(g.caller, 'fwaiting', 'A')
end

-- test_a_follower_never_waits_towards_a_write_it_may_not_make checks that
-- patience never turns a follower write into a wait: the refusal comes at
-- once, whichever name the CALL carries.
function g.test_a_follower_never_waits_towards_a_write_it_may_not_make()
    local cn = fixture.connect(g.follower, CALLER, CALLER_PASSWORD)
    local out = fixture.timed_call(cn, ACQUIRE,
                                   {'fwriting', TTL, {token = 'W', timeout = LONG_PATIENCE}})
    t.assert(not out.ok and out.res.type == 'ClientError' and out.res.code == 7,
             'a follower write dies on the core read-only refusal')
    t.assert(out.elapsed < ANSWERED_AT_ONCE,
             ('patience did not turn the refusal into a wait, %.3f s'):format(out.elapsed))
    cn:close()
    t.assert_equals(fixture.acquire_verdict(g.caller, 'fwriting', TTL, {token = 'A'}), 'A',
                    'the follower wrote nothing')
    fixture.release_verdict(g.caller, 'fwriting', 'A')
end

-- test_an_orphaned_waiter_still_takes_the_lock checks that a CALL keeps
-- running after the client goes away, the core behavior the wait leans on,
-- so a waiter whose answer was lost can still win the lock.
function g.test_an_orphaned_waiter_still_takes_the_lock()
    g.caller:call(ACQUIRE, {'orphan', DYING_LEASE, {token = 'A'}})
    local w = park_call(g.rw, {'orphan', TTL, {token = 'W', timeout = LONG_PATIENCE}})
    fiber.sleep(1)
    w.cn:close()
    fixture.wait_until(function()
        return fixture.acquire_verdict(g.caller, 'orphan', TTL, {token = 'W'}) == 'W'
    end, 'the orphaned CALL to take the dead lease')

    t.assert_equals(w.join().res.type, 'ClientError', 'the orphaned CALL has nobody to answer')
    t.assert_equals(fixture.release_verdict(g.caller, 'orphan', 'A'), errors.STALE_TOKEN.type,
                    'the lease the orphaned waiter raced is fenced out of its own name')
end

gf.before_all(function()
    gf.cluster = fixture.start_cluster('wire_failover', storage_config())
    gf.m1, gf.m2 = gf.cluster.m1, gf.cluster.m2
    gf.rw = fixture.find_rw({gf.m1, gf.m2})
    gf.standby = fixture.followers_of({gf.m1, gf.m2}, gf.rw)[1]
end)

gf.after_all(function()
    fixture.stop_cluster(gf.cluster)
    gf.cluster, gf.rw, gf.standby = nil, nil, nil
end)

-- test_the_survivor_fences_the_carried_lease checks that the token a dead
-- master carried still fences on the instance that wins the election.
function gf.test_the_survivor_fences_the_carried_lease()
    local cn = fixture.connect(gf.rw, CALLER, CALLER_PASSWORD)
    cn:call(ACQUIRE, {'carry', 3600, {token = 'PT'}})
    cn:close()
    local standby_cn = fixture.connect(gf.standby, CALLER, CALLER_PASSWORD)
    fixture.wait_until(function()
        return fixture.acquire_verdict(standby_cn, 'carry', TTL, {token = 'x'}) == errors.IN_USE.type
    end, 'the carried lease to reach the standby')

    gf.rw.process:kill(9)
    fixture.wait_until(function()
        return fixture.ro_answer(gf.standby) == 'false'
    end, ('%s to win the election'):format(gf.standby.alias), 30)

    t.assert_equals(fixture.acquire_verdict(standby_cn, 'carry', 3600, {token = 'x'}),
                    errors.IN_USE.type, 'the carried lease is still held on the survivor')
    t.assert_equals(fixture.acquire_verdict(standby_cn, 'carry', 3600, {token = 'PT'}), 'PT',
                    'the token carried across the crash still fences')
    standby_cn:close()
end

-- test_the_survivor_answers_a_fresh_write checks that the new master serves
-- an is_sync write of its own, so the lock service is writable again without
-- any operator action.
function gf.test_the_survivor_answers_a_fresh_write()
    local cn = fixture.connect(gf.standby, CALLER, CALLER_PASSWORD)
    local taken = cn:call(ACQUIRE, {'fresh-after-failover', 3600})
    t.assert_equals(#taken.token, 36, 'minting works on the promoted instance')
    t.assert_equals(fixture.release_verdict(cn, 'fresh-after-failover', taken.token), 'released',
                    'and the new master answers its own release')
    cn:close()
end

-- The deferred-registration group pins how the role reaches the wire
-- surface: it registers only on entering read-write, so a follower takes the
-- surface at its promotion rather than at boot, and a surface dropped while
-- the instance stays read-write stays dropped instead of being rebuilt by
-- the next status delivery.
gd.before_all(function()
    gd.cluster = fixture.start_cluster('deferred_registration', storage_config())
    gd.m1, gd.m2 = gd.cluster.m1, gd.cluster.m2
    gd.rw = fixture.find_rw({gd.m1, gd.m2})
    gd.standby = fixture.followers_of({gd.m1, gd.m2}, gd.rw)[1]
    gd.caller = fixture.connect(gd.rw, CALLER, CALLER_PASSWORD)
    gd.admin = fixture.connect(gd.rw, ADMIN, ADMIN_PASSWORD)
    gd.standby_cn = fixture.connect(gd.standby, CALLER, CALLER_PASSWORD)
    gd.standby_admin = fixture.connect(gd.standby, ADMIN, ADMIN_PASSWORD)
end)

gd.after_all(function()
    for _, cn in ipairs({gd.caller, gd.admin, gd.standby_cn, gd.standby_admin}) do
        if cn ~= nil then
            pcall(cn.close, cn)
        end
    end
    gd.caller, gd.admin, gd.standby_cn, gd.standby_admin = nil, nil, nil, nil
    fixture.stop_cluster(gd.cluster)
    gd.cluster, gd.rw, gd.standby = nil, nil, nil
end)

-- punch_a_hole takes the whole surface away on the master the way an
-- operator would: the procedures by their schema entries, the space by the
-- published management entry. All three are schema writes, so the follower
-- loses the surface the same way.
local function punch_a_hole(srv)
    srv:eval([[
        box.schema.func.drop('dlm.acquire', {if_exists = true})
        box.schema.func.drop('dlm.release', {if_exists = true})
        require('dlm').free()
    ]])
end

-- superuser_verdict runs one CALL as the harness superuser, whose answer
-- about a missing procedure is the core's own and cannot be confused with a
-- grant: a EXECUTE-granted account loses its grant as soon as the procedure
-- is gone and hears a denial instead.
local function superuser_verdict(cn, name)
    local ok, res = pcall(cn.call, cn, name, {'hole', TTL, {token = 'T1'}})
    if ok then
        return 'granted'
    end
    return res.type
end

-- test_a_hole_is_not_rebuilt_while_the_master_stands_rw checks that
-- election chatter broadcasting a read-write status never rebuilds a
-- surface the suite dropped: a role taking the broadcast as a reason to
-- register would hide a failover hole within a tenth of a second.
function gd.test_a_hole_is_not_rebuilt_while_the_master_stands_rw()
    punch_a_hole(gd.rw)

    local rebuilt, samples = {}, 0
    local until_at = fiber.time() + 3
    while fiber.time() < until_at do
        local seen_by_superuser = superuser_verdict(gd.admin, ACQUIRE)
        local seen_by_caller = superuser_verdict(gd.caller, ACQUIRE)
        if seen_by_superuser ~= 'ClientError' then
            rebuilt[#rebuilt + 1] = ('sample %d: the superuser saw %s')
                :format(samples + 1, seen_by_superuser)
        end
        if seen_by_caller ~= 'AccessDeniedError' then
            rebuilt[#rebuilt + 1] = ('sample %d: the CALLer saw %s')
                :format(samples + 1, seen_by_caller)
        end
        samples = samples + 1
        fiber.sleep(0.1)
    end
    t.assert(samples >= 10, ('the window only sampled %d times'):format(samples))
    t.assert_equals(rebuilt, {}, 'no delivery rebuilt the surface while the instance stayed read-write')
end

-- test_the_promoted_follower_registers_the_surface checks that a promoted
-- follower registers the surface from the status delivery rather than from
-- a startup pass it did not run, and that it saw the drop because nothing
-- rebuilt it.
function gd.test_the_promoted_follower_registers_the_surface()
    punch_a_hole(gd.rw)
    fixture.wait_until(function()
        return superuser_verdict(gd.standby_admin, ACQUIRE) == 'ClientError'
    end, 'the drop to reach the standby')

    gd.rw.process:kill(9)
    fixture.wait_until(function()
        return fixture.ro_answer(gd.standby) == 'false'
    end, 'the follower to win the election', 30)
    fixture.wait_until(function()
        return fixture.acquire_verdict(gd.standby_cn, 'promotion', TTL, {token = 'P'}) == 'P'
    end, 'the promoted follower to register the surface', 30)

    t.assert_equals(fixture.release_verdict(gd.standby_cn, 'promotion', 'P'), 'released',
                    'the promoted instance serves the surface it registered itself')
end

g.before_all(function()
    g.cluster = fixture.start_cluster('wire_cluster', storage_config({voter = true}))
    g.m1, g.m2 = g.cluster.m1, g.cluster.m2
    g.rw = fixture.find_rw({g.m1, g.m2})
    g.follower = fixture.followers_of({g.m1, g.m2}, g.rw)[1]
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
    g.cluster, g.rw, g.follower = nil, nil, nil
end)
