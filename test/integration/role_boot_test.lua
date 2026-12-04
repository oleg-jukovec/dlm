--- The role as a config entry: one instance that names `roles.dlm`, booted
--- through the harness rather than through the library, and the same instance
--- with an entry the role refuses. The surface is pinned by what answers, and
--- a refused boot by what the applier writes and by what stays undefined.
local t = require('luatest')
local fio = require('fio')
local yaml = require('yaml')
local cluster = require('luatest.cluster')
local cbuilder = require('luatest.cbuilder')

local fixture = require('test.integration.cluster_fixture')

local g = t.group('dlm_role_boot')
local gr = t.group('dlm_role_boot_refused')

local ACQUIRE = 'dlm.acquire'
local RELEASE = 'dlm.release'
local ROLE = 'roles.dlm'
local TTL = 30

-- ADMIN is the superuser this suite's own config declares: the suites that
-- boot a documented example borrow luatest's superuser from the fixture,
-- while this suite writes its config by hand.
local ADMIN = 'client'
local ADMIN_PASSWORD = 'secret'

-- boot_credentials is the users block both hand-written configs declare.
-- The `replicator` entry pairs with the login cbuilder's default
-- iproto.advertise.peer names: the applier patches that login into the
-- replication peer URIs, and a login the config names must be a user the
-- config defines, so replacing credentials must keep the pairing.
local function boot_credentials()
    return {
        users = {
            [ADMIN] = {password = ADMIN_PASSWORD, roles = {'super'}},
            replicator = {password = 'secret', roles = {'replication'}},
        },
    }
end

-- This suite is not a documented example: it writes its own config and names
-- its own listen ports, because ports are host-global and the example-booted
-- suites already own the ranges their blocks declare. It gives the instance
-- the election the documented single-node block gives its solo instance,
-- because a lock write needs an instance that owns the
-- synchronous-transaction queue.
local LISTEN = '127.0.0.1:3331'
local REFUSED_LISTEN = '127.0.0.1:3341'

-- APPLIER_REFUSAL is the line the config applier writes for a role that
-- refuses its entry: the core's own wording, naming the role and what to do
-- with the entry.
local APPLIER_REFUSAL = 'Wrong config for role roles.dlm: roles.dlm: '
                        .. 'no configuration parameters are defined, '
                        .. 'remove the roles_cfg entry'

-- REFUSAL_WINDOW bounds how long the output of a refused boot is waited for:
-- the core writes the line as it dies.
local REFUSAL_WINDOW = 20

-- single_boot builds the one-instance config. `listen` is the address the
-- instance binds, and `entry`, when given, the roles_cfg entry it hands the
-- role module.
local function single_boot(listen, entry)
    return cbuilder:new()
        :add_instance('solo', {
            roles = {ROLE},
            roles_cfg = entry ~= nil and {[ROLE] = entry} or nil,
            iproto = {listen = {{uri = listen}}},
        })
        :set_global_option('replication', {failover = 'election'})
        :set_global_option('credentials', boot_credentials())
        :config()
end

-- instance_slot finds the solo entry of a built config, wherever the default
-- group and replicaset put it.
local function instance_slot(config)
    for _, group in pairs(config.groups or {}) do
        for _, replicaset in pairs(group.replicasets or {}) do
            local slot = (replicaset.instances or {}).solo
            if slot ~= nil then
                return slot
            end
        end
    end
end

-- drop_the_role_from_the_config rewrites the cluster's own config.yaml
-- without the role, leaving credentials, iproto and the election alone. The
-- rewrite is atomic: the config watcher may pick the file up the moment it
-- changes and must never see a half-written file.
local function drop_the_role_from_the_config(dir)
    local config_file = fio.pathjoin(dir, 'config.yaml')
    local file = assert(io.open(config_file, 'r'))
    local config = yaml.decode(assert(file:read('a')))
    assert(file:close())

    local slot = instance_slot(config)
    assert(slot ~= nil, 'the cluster must define the solo instance')
    slot.roles = nil
    local staged = config_file .. '.new'
    file = assert(io.open(staged, 'w'))
    file:write(yaml.encode(config))
    assert(file:close())
    assert(os.rename(staged, config_file), 'the rewritten config must replace the old one')
end

g.before_all(function()
    g.dir = fixture.fresh_dir('role_boot')
    g.cluster = cluster:new(single_boot(LISTEN, nil), {setsearchroot = false},
                            {dir = g.dir, auto_cleanup = false})
    g.cluster:start()
    g.solo = g.cluster.solo
    g.admin = fixture.connect(g.solo, ADMIN, ADMIN_PASSWORD)
end)

g.after_all(function()
    if g.admin ~= nil then
        pcall(g.admin.close, g.admin)
        g.admin = nil
    end
    fixture.stop_cluster(g.cluster)
    g.cluster, g.solo, g.dir = nil, nil, nil
end)

-- test_the_booted_instance_answers_the_two_procedures checks that an instance
-- naming the role registers the whole surface during its own boot: both names
-- are served by a CALL.
function g.test_the_booted_instance_answers_the_two_procedures()
    t.assert_equals(fixture.acquire_verdict(g.admin, 'rb-surface', TTL, {token = 'T1'}), 'T1',
                    'a booted instance serves dlm.acquire')
    t.assert_equals(fixture.release_verdict(g.admin, 'rb-surface', 'T1'), 'released',
                    'and serves dlm.release')
end

-- test_the_booted_instance_serves_the_surface_in_process_too checks that the
-- library the role loaded is the published one and works in the same instance
-- where the CALL surface answered.
function g.test_the_booted_instance_serves_the_surface_in_process_too()
    local answers = g.solo:eval([[
        local dlm = require('dlm')
        local taken = dlm.acquire('rb-in-process', 30, {token = 'P'})
        local ok = pcall(dlm.release, 'rb-in-process', taken.token)
        return {dlm._VERSION, taken.token == 'P' and ok and 'released' or 'refused'}
    ]])

    t.assert_equals(answers[1], require('dlm')._VERSION,
                    'the instance loaded the same library version the suite runs against')
    t.assert_equals(answers[2], 'released', 'and its in-process answers work')
end

-- test_the_instance_loads_the_installed_tree checks that both the role and the
-- library come from the installed rock rather than from the source tree beside
-- the test, which is what keeps an integration instance honest about what it
-- runs. The negative control for this pin: with the installed tree in place,
-- moving the installed roles/dlm.lua away must make the boot fail, so a boot
-- that passes proves the copy under .rocks is the one being tested.
function g.test_the_instance_loads_the_installed_tree()
    local loaded = g.solo:eval([[
        local found = {}
        for _, entry in ipairs({'dlm', 'roles.dlm'}) do
            local source = debug.getinfo(require(entry).acquire
                                         or require(entry).apply).source
            found[#found + 1] = source:gsub('^@', '')
        end
        return found
    ]])

    local outside = {}
    for _, source in ipairs(loaded) do
        if source:find('/share/tarantool/', 1, true) == nil then
            outside[#outside + 1] = source
        end
    end
    t.assert_equals(#loaded, 2, 'both the library and the role report where they were loaded from')
    t.assert_equals(outside, {}, 'both were loaded from the installed tree')
end

-- test_readme_states_that_the_role_takes_no_parameters checks that README
-- tells a config author the role takes no parameters, since a role that took
-- parameters would accept the entries this suite refuses.
function g.test_readme_states_that_the_role_takes_no_parameters()
    fixture.assert_installation_note()
end

-- test_the_core_stops_the_role_when_the_role_leaves_the_config checks that
-- once the live config stops naming the role the surface the role registered
-- keeps answering and the instance keeps running, because leaving the config
-- must not take a service down mid-flight.
function g.test_the_core_stops_the_role_when_the_role_leaves_the_config()
    drop_the_role_from_the_config(g.dir)
    g.solo:eval("return require('config'):reload()")
    local verdict = fixture.acquire_verdict(g.admin, 'rb-after-reload', TTL, {token = 'T1'})
    local roles = g.solo:eval("return require('config'):get('roles')")
    fixture.release_verdict(g.admin, 'rb-after-reload', 'T1')

    t.assert_equals(roles, nil, 'the live config no longer names the role')
    t.assert_equals(verdict, 'T1', 'the surface still answers after the role left the config')
    t.assert_equals(g.solo:eval("return box.info.status"), 'running',
                    'and stopping the role did not disturb the instance')
end

gr.before_all(function()
    gr.dir = fixture.fresh_dir('role_boot_refused')
    gr.refused = cluster:new(single_boot(REFUSED_LISTEN, {param = 'value'}),
                             {setsearchroot = false}, {dir = gr.dir, auto_cleanup = false})
    gr.booted = pcall(gr.refused.start, gr.refused)
end)

gr.after_all(function()
    if gr.second_cn ~= nil then
        pcall(gr.second_cn.close, gr.second_cn)
        gr.second_cn = nil
    end
    if gr.second ~= nil then
        fixture.stop_cluster(gr.second)
        gr.second = nil
    end
    fixture.stop_cluster(gr.refused)
    gr.refused, gr.booted, gr.dir = nil, nil, nil
end)

-- test_a_refused_entry_ends_the_boot_with_the_applier_naming_the_role checks
-- that the entry the role refuses stops the boot and the applier's own line is
-- written exactly once: an entry refused twice, or a role that logged its way
-- past the refusal, shows up here.
function gr.test_a_refused_entry_ends_the_boot_with_the_applier_naming_the_role()
    local output = ''
    fixture.wait_until(function()
        output = fixture.read_file(gr.refused.solo.log_file)
        return output:find(APPLIER_REFUSAL, 1, true) ~= nil
    end, 'the applier to write its refusal', REFUSAL_WINDOW)

    t.assert_equals(gr.booted, false, 'the instance with a refused entry never came up')
    t.assert_equals(fixture.count_lines(output, APPLIER_REFUSAL), 1,
                    'the applier names the refused role and the entry once')
end

-- test_the_refused_boot_installed_nothing checks that the same data directory,
-- booted again with the role left out of `roles:`, answers both published
-- names as names that were never defined.
function gr.test_the_refused_boot_installed_nothing()
    gr.second = cluster:new(cbuilder:new()
        :add_instance('solo', {iproto = {listen = {{uri = REFUSED_LISTEN}}}})
        :set_global_option('credentials', boot_credentials())
        :config(), {setsearchroot = false}, {dir = gr.dir, auto_cleanup = false})
    gr.second:start()
    gr.second_cn = fixture.connect(gr.second.solo, ADMIN, ADMIN_PASSWORD)

    fixture.call_core_error(gr.second_cn, ACQUIRE, {'rb-nothing', TTL}, 'ClientError', 33)
    fixture.call_core_error(gr.second_cn, RELEASE, {'rb-nothing', 'T1'}, 'ClientError', 33)
end
