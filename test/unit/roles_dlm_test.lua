-- Unit tests for the parts of the role that need no box: the fields
-- the core requires, the config verdict validate() makes, the log-only
-- lifecycle methods, the one global hook key the role installs, and the
-- watcher rule that decides which box.status delivery registers the
-- surface.
--
-- The rule is the whole point of these tests. A registration that
-- fires on the wrong delivery silently rebuilds a surface an operator
-- dropped, and on a live cluster it hides the drop from the follower
-- that is about to be promoted. Nothing here touches box, so no
-- registration attempt may happen: in this process nothing has been
-- registered and nothing is deferred, so a bare rule that reached box
-- would raise on box.info instead of staying quiet.

local t = require('luatest')
local yaml = require('yaml')

local g = t.group('dlm_role_unit')

-- The message roles/dlm.lua raises for a rejected entry, verbatim.
local REJECT_MSG = 'roles.dlm: no configuration parameters are defined, ' ..
    'remove the roles_cfg entry'

-- test_role_defines_the_contract_the_core_expects checks that the role
-- exposes every method the core calls during a config pass, so loading
-- it cannot abort startup.
function g.test_role_defines_the_contract_the_core_expects()
    local role = require('roles.dlm')
    for _, name in ipairs({'validate', 'apply', 'stop', 'on_event'}) do
        t.assert_type(role[name], 'function', ('role.%s must be a function'):format(name))
    end
end

-- test_validate_accepts_no_entry_and_an_empty_one checks the two
-- accepted shapes: no entry addresses the role, or the entry declares
-- no parameters.
function g.test_validate_accepts_no_entry_and_an_empty_one()
    local role = require('roles.dlm')
    role.validate(nil)
    role.validate({})
end

-- test_validate_rejects_any_entry_with_a_parameter checks that every
-- shape carrying something raises the fixed message. Exact equality
-- pins the plain level-0 raise: a level-1 raise prepends a file
-- position, a box.error is a table.
function g.test_validate_rejects_any_entry_with_a_parameter()
    local role = require('roles.dlm')
    local rejected = {
        {foo = 'bar'},
        {foo = {bar = 1}},
        {[1] = 2},
        {'a'},
        {[1] = {}},
        1, 0, '', 'dlm', true, false,
    }
    for _, config in ipairs(rejected) do
        local ok, err = pcall(role.validate, config)
        t.assert(not ok, ('validate(%s) must reject'):format(yaml.encode(config)))
        t.assert_equals(err, REJECT_MSG,
                        'the rejection must be the fixed message, raised at ' ..
                        'level 0 and not as a box.error')
    end
end

-- test_stop_does_not_touch_the_surface checks that stopping the role
-- leaves nothing down: the stored functions and the space outlive the
-- role, and dropping them is an explicit act.
function g.test_stop_does_not_touch_the_surface()
    local role = require('roles.dlm')
    role.stop()
    role.stop()
end

-- test_install_gc_hook_installs_the_one_global_key checks who owns the
-- key a garbage collection task resolves: the role points the public
-- entry's own name at the core cutter as one flat key of the globals,
-- and no global `dlm` table comes with it. That requiring the library
-- installs no name at all is pinned from the other side by
-- test/unit/dlm_test.lua, and that apply() is what installs the key in
-- a booted instance by the wire and GC suites.
function g.test_install_gc_hook_installs_the_one_global_key()
    local core = require('dlm.core')
    local role = require('roles.dlm')
    t.assert_type(role, 'table')
    t.assert(rawget(_G, 'dlm.iterate_expired') == nil,
             'requiring the role may not install the hook key itself')
    role.install_gc_hook()
    t.assert(rawget(_G, 'dlm.iterate_expired') == core.iterate_expired,
             'the hook key must resolve to the core cutter')
    t.assert(rawget(_G, 'dlm') == nil, 'the role may not install a global dlm table')
end

-- test_watcher_rule_never_registers_on_a_status_that_is_not_read_write
-- checks that read-only, empty and malformed statuses are no-ops for
-- every history.
function g.test_watcher_rule_never_registers_on_a_status_that_is_not_read_write()
    local role = require('roles.dlm')
    local histories = {
        {},
        {last_ro = true},
        {last_ro = false},
        {deferred = true},
        {registered = true},
        {registered = true, last_ro = true},
        {registered = true, deferred = true},
    }
    for _, history in ipairs(histories) do
        t.assert(not role.watcher_rule(history, true),
                 'a read-only status must not register')
        t.assert(not role.watcher_rule(history, nil),
                 'a status without a read-only flag must not register')
        for _, junk in ipairs({'false', 0, 'x'}) do
            t.assert(not role.watcher_rule(history, junk),
                     'a status that is not the boolean false must not register')
        end
    end
end

-- test_watcher_rule_runs_the_registration_that_apply_deferred checks
-- the deferral: apply() found the instance read-only, so the
-- registration waits for a read-write status. It must fire whether or
-- not the watcher also saw the read-only state, because a promotion
-- can be broadcast before the role watcher is attached and a late
-- first delivery still has to register.
function g.test_watcher_rule_runs_the_registration_that_apply_deferred()
    local role = require('roles.dlm')
    t.assert(role.watcher_rule({deferred = true}, false),
             'the first read-write status runs the deferred registration')
    t.assert(role.watcher_rule({deferred = true, last_ro = true}, false),
             'a read-write status that follows a read-only one runs it too')
    t.assert(role.watcher_rule({deferred = true, last_ro = false}, false),
             'a read-write status that repeats the last one runs it too')
end

-- test_watcher_rule_registers_a_second_time_only_on_re_entry checks
-- what the registration flag does after the first pass: only a status
-- that follows a read-only one may register again.
function g.test_watcher_rule_registers_a_second_time_only_on_re_entry()
    local role = require('roles.dlm')
    t.assert(role.watcher_rule({registered = true, last_ro = true}, false),
             're-entering read-write may rebuild the surface')
end

-- test_watcher_rule_leaves_a_dropped_surface_dropped checks the hole
-- case measured on a live cluster: this process has registered, the
-- surface was dropped since, and the core delivers a read-write status
-- that is not a change. Rebuilding there is what made a failover test
-- race against the role itself, so the hole must stay open.
function g.test_watcher_rule_leaves_a_dropped_surface_dropped()
    local role = require('roles.dlm')
    -- The status the core delivers right after apply(): a state, not a
    -- change, and apply() has already registered in this process.
    t.assert(not role.watcher_rule({registered = true}, false),
             'the status that follows a startup registration must not register')
    -- A later read-write status with no read-only status in between.
    t.assert(not role.watcher_rule({registered = true, last_ro = false}, false),
             'a repeated read-write status must not rebuild a dropped surface')
    -- Nothing has registered here and nothing is deferred: a status
    -- alone is not a reason to write a schema.
    t.assert(not role.watcher_rule({}, false),
             'a bare history must not register')
    t.assert(not role.watcher_rule({last_ro = true}, false),
             'a transition with no registration behind it must not register')
end

-- test_on_event_stays_out_of_box_for_statuses_it_must_not_register
-- checks the same decision through the real entry point: nothing is
-- registered and nothing is deferred in this process, so every
-- delivery, including a read-write transition, must return before any
-- box state is read. There is no box here, so a registration attempt
-- would show up as an error rather than as a silent no-op.
function g.test_on_event_stays_out_of_box_for_statuses_it_must_not_register()
    local role = require('roles.dlm')
    role.on_event(nil, 'config.apply', {is_ro = false})
    role.on_event(nil, 'box.status', nil)
    role.on_event(nil, 'box.status', {is_ro = true})
    role.on_event(nil, 'box.status', {is_ro = false})
    role.on_event(nil, 'box.status', {is_ro = false})
end
