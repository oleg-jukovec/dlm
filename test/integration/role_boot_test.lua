-- Integration tests for the dlm role's lifecycle: the core calls
-- validate() before apply(), stop() fires when the role leaves the
-- config, and the instance must come up with the role active -- which
-- means the real dlm.init() and function registration run during boot.
-- A roles_cfg entry carrying a parameter is the one config the role
-- refuses: the boot must be refused outright and must not install
-- anything.
--
-- Why the boot works only against the installed rock: luatest's
-- default setsearchroot() exposes the source tree to started
-- instances; the `setsearchroot = false` server option cuts that off,
-- the work directory lives under the repository so the ancestor walk
-- finds ./.rocks/share/tarantool, and the fallback `override/` tree is
-- deliberately absent from the started instance's directory. A missing
-- entry in the rockspec's install map therefore fails the instance
-- startup, not just a path check.
local t = require('luatest')
local bit = require('bit')
local fiber = require('fiber')
local fio = require('fio')
local yaml = require('yaml')
local cbuilder = require('luatest.cbuilder')
local cluster = require('luatest.cluster')

local fixture = require('test.integration.cluster_fixture')

local g = t.group('dlm_role_boot')

-- The module name in the config and the identity the role installs as.
local ROLE_MODULE = 'roles.dlm'

-- An installed module shows up in debug.getinfo() as '@' followed by its
-- absolute path inside the installed tree.
local installed_role_source =
    '@' .. fio.pathjoin(fixture.repo_root, '.rocks', 'share', 'tarantool',
                        'roles', 'dlm.lua')

-- The version string the started instance must report, proving that
-- `require('dlm')` resolves too; the runner reads it from the source
-- tree, so a version bump never needs an edit here.
local expected_version = require('dlm.version')

-- A started instance never gets an `override/` tree, and with
-- `setsearchroot = false` its only route to a `roles:` module is the
-- `.rocks/share/tarantool` tree of the cwd or an ancestor of it. The
-- cluster dir is under the repository, so that tree is the installed
-- one and the source tree stays unreachable.
local ROLE_MODULE_PATH = table.concat(ROLE_MODULE:split('.'), '/') .. '.lua'

-- The role's INFO lines: validate logs unconditionally (the core
-- calls it before every apply pass), apply logs on the RW path; the
-- core logs the last string itself when a role's stop() raises.
local VALIDATED_LOG = 'dlm role validated'
local APPLIED_LOG = 'dlm role applied on the RW instance'
local STOPPED_LOG = 'dlm role stopped'
local STOP_ERROR_LOG = 'Error stopping role'

-- The role's rejection text and the applier's prefix: a refused boot
-- prints the two as one line.
local ROLE_REJECTION = 'roles.dlm: no configuration parameters are ' ..
    'defined, remove the roles_cfg entry'
local APPLIER_PREFIX = 'Wrong config for role roles.dlm: '

-- The lock space name and a stored function name: they sit in a data
-- file's bytes only once a dlm create record reached it.
local DLM_RECORD_NEEDLES = {'dlm_locks', 'dlm.acquire'}

-- The runner's own binary: a refused boot must start from the same
-- tarantool that loaded the installed rocks under the repository.
local tarantool_bin = arg[-1]

-- Wait for a pattern to turn up in the instance log, which the core
-- writes asynchronously: luatest's grep_log does not wait.
local function grep_log_within(srv, pattern, timeout_sec)
    local deadline = fiber.time() + timeout_sec
    while true do
        local line = srv:grep_log(pattern, math.huge)
        if line ~= nil then
            return line
        end
        if fiber.time() >= deadline then
            return nil
        end
        fiber.sleep(0.25)
    end
end

-- Returns the first log line number for each of several plain
-- substrings, or nil while any of them is still missing. Comparing the
-- numbers is how the validate-before-apply order is checked.
local function first_log_lines_within(srv, patterns, timeout_sec)
    local deadline = fiber.time() + timeout_sec
    while true do
        local found = {}
        local file = assert(io.open(srv.log_file, 'r'))
        local lineno = 0
        for line in file:lines() do
            lineno = lineno + 1
            for _, pattern in ipairs(patterns) do
                if found[pattern] == nil and line:find(pattern, 1, true) then
                    found[pattern] = lineno
                end
            end
        end
        assert(file:close())

        local missing
        for _, pattern in ipairs(patterns) do
            if found[pattern] == nil then
                missing = pattern
            end
        end
        if missing == nil then
            return found
        end
        if fiber.time() >= deadline then
            return nil
        end
        fiber.sleep(0.25)
    end
end

-- Builds a cbuilder config for a single instance. The instance is the
-- RW master (declarative `database.mode: rw`): the real role writes on
-- apply() — dlm.init() creates the space, the funcs are registered —
-- and only an RW instance can bootstrap its data directory in the
-- first place. `entry`, when given, becomes the roles_cfg entry the
-- instance hands the role module.
local function boot_config(entry)
    return cbuilder:new()
        :add_instance('solo', {
            roles = {ROLE_MODULE},
            roles_cfg = entry ~= nil and {[ROLE_MODULE] = entry} or nil,
            database = {mode = 'rw'},
        })
        :config()
end

-- Starts a fresh single-instance cluster, returning the cluster and
-- its directory. The caller must store the cluster on the group before
-- start() so that a dying boot is still stopped by after_all.
local function start_boot_cluster(name, entry)
    local dir = fixture.fresh_dir(name)
    local c = cluster:new(boot_config(entry), {setsearchroot = false},
        {dir = dir, auto_cleanup = false})
    return c, dir
end

-- Find the solo entry in a cbuilder-produced config, wherever the
-- default group-001/replicaset-001 layout puts it.
local function instance_entry(config, name)
    for _, group in pairs(config.groups or {}) do
        for _, replicaset in pairs(group.replicasets or {}) do
            local entry = (replicaset.instances or {})[name]
            if entry ~= nil then
                return entry
            end
        end
    end
end

-- Drop the role from the instance's `roles` list in the cluster config
-- file, leaving everything else (credentials, iproto, the master flag)
-- alone. The rewrite is atomic: the `config.reload: auto` file watcher
-- may pick the file up the moment it changes, and must never see a
-- half-written config.
local function drop_role_from_config(dir)
    local config_file = fio.pathjoin(dir, 'config.yaml')
    local file = assert(io.open(config_file, 'r'))
    local config = yaml.decode(assert(file:read('a')))
    assert(file:close())

    local entry = instance_entry(config, 'solo')
    if entry == nil then
        error('the config must define the solo instance')
    end
    t.assert_equals(entry.roles, {ROLE_MODULE})

    entry.roles = nil
    local tmp_name = config_file .. '.new'
    file = assert(io.open(tmp_name, 'w'))
    file:write(yaml.encode(config))
    assert(file:close())
    t.assert(os.rename(tmp_name, config_file),
             ('cannot rename %s to %s'):format(tmp_name, config_file))
end

-- refuse_boot_run starts one instance in a fresh directory under the
-- repository, config written by hand and no searchroot injected: an
-- ancestor's `.rocks` tree is the only route to the role module, the
-- started directory has none of its own. The whole output lands in a
-- capture file next to the config, because with no `log:` option the
-- core logs the refusal to stderr.
local function refuse_boot_run(name, config)
    local dir = fixture.fresh_dir(name)
    local file = assert(io.open(fio.pathjoin(dir, 'config.yaml'), 'w'))
    file:write(yaml.encode(config))
    assert(file:close())

    local out_name = 'refused_output.txt'
    local command = ("cd %q && %q --name solo --config config.yaml > %q 2>&1"
                     ):format(dir, tarantool_bin, out_name)
    return {exit_code = bit.rshift(os.execute(command), 8),
            output = fixture.read_file(fio.pathjoin(dir, out_name)),
            dir = dir}
end

-- Asserts a refused boot exited 1 and its output carries both the
-- applier's prefix and the role's rejection. `entry` spells the
-- roles_cfg entry under test, for the failure message.
local function assert_refused_boot(run, entry)
    t.assert_equals(run.exit_code, 1,
                    ('a config whose %s entry is %s must exit 1')
                    :format(ROLE_MODULE, entry))
    t.assert_str_contains(run.output, APPLIER_PREFIX,
                          'the applier must name the refused role')
    t.assert_str_contains(run.output, ROLE_REJECTION,
                          'the line must carry the role message')
end

g.before_all(function()
    local c, dir = start_boot_cluster('role_boot')
    g.cluster = c
    g.cluster_dir = dir
    c:start()
end)

g.after_all(function()
    for _, name in ipairs({'cluster', 'reload_cluster', 'empty_entry_cluster',
                           'misspelled_cluster'}) do
        local c = g[name]
        if c ~= nil then
            pcall(c.stop, c)
            g[name] = nil
        end
    end
    g.cluster_dir = nil
end)

-- test_instance_boots_with_the_role checks that the boot works with
-- the role active: the whole registration path (space + functions)
-- survives a real instance startup, and the instance came up as the
-- RW master.
function g.test_instance_boots_with_the_role()
    t.assert_equals(g.cluster.solo:eval('return box.info.name'), 'solo')
    t.assert_equals(g.cluster.solo:eval('return box.info.ro'), false)
    local has_space, has_acquire, has_release = g.cluster.solo:eval([[
        return box.space.dlm_locks ~= nil,
               box.func['dlm.acquire'] ~= nil,
               box.func['dlm.release'] ~= nil
    ]])
    t.assert(has_space, 'dlm.init must have created dlm_locks during boot')
    t.assert(has_acquire, 'dlm.acquire must be registered during boot')
    t.assert(has_release, 'dlm.release must be registered during boot')
end

-- test_core_validates_before_apply checks that the role is validated
-- before it is applied: both log lines prove the core called them
-- (validate() has no other effect, and this RW instance logged its
-- apply line).
function g.test_core_validates_before_apply()
    local lines = first_log_lines_within(
        g.cluster.solo, {VALIDATED_LOG, APPLIED_LOG}, 5)
    t.assert(lines ~= nil, 'the instance log must contain both role lines')
    t.assert(lines[VALIDATED_LOG] < lines[APPLIED_LOG],
             ('validate must come before apply, got lines %s and %s')
             :format(lines[VALIDATED_LOG], lines[APPLIED_LOG]))
end

-- test_apply_does_not_abort_the_instance checks that apply() never
-- raises: a raise kills the instance with 'Error applying role
-- roles.dlm', so the log must be free of that marker and of fatal
-- lines, and the instance must be alive.
function g.test_apply_does_not_abort_the_instance()
    local srv = g.cluster.solo
    t.assert(srv:grep_log('Error applying role', math.huge) == nil,
             'apply() must not raise at startup')
    t.assert(srv:grep_log('can.t initialize storage', math.huge) == nil,
             'the role must not make box.cfg fail')
    t.assert_equals(srv:eval('return box.info.name'), 'solo')
end

-- test_role_is_loaded_from_the_installed_tree checks that the applied
-- role is the copy the rockspec installed into the .rocks tree, not
-- the source-tree file: the chunk source of its apply() is
-- definitive.
function g.test_role_is_loaded_from_the_installed_tree()
    local matches, source = g.cluster.solo:eval([[
        local expected_source = ...
        local info = debug.getinfo(require('roles.dlm').apply, 'S')
        return info.source == expected_source, info.source
    ]], {installed_role_source})
    t.assert_equals(source, installed_role_source)
    t.assert(matches, 'the role must be loaded from the installed tree')
end

-- test_library_resolves_from_the_installed_tree_only checks that a
-- started instance resolves `require('dlm')` (the role's apply()
-- calls it) and `require('dlm.core')` (the stored function bodies
-- reference it) from the installed tree only. The negative control is
-- the fixture itself: the instance's own directory carries no
-- `override/` tree, and luatest was told not to set a searchroot, so
-- the source tree is on no search path.
function g.test_library_resolves_from_the_installed_tree_only()
    local version = g.cluster.solo:eval('return require("dlm")._VERSION')
    t.assert_equals(version, expected_version)
    local has_core = g.cluster.solo:eval(
        'return require("dlm.core").acquire ~= nil')
    t.assert(has_core, 'dlm.core must resolve from the installed tree')

    local override = fio.pathjoin(g.cluster_dir, 'override', ROLE_MODULE_PATH)
    t.assert(not fio.path.exists(override),
             ('the instance directory must not shadow the installed tree ' ..
              'with an override copy: %s exists'):format(override))
end

-- test_refused_boot_names_the_role_and_says_the_entry_must_go checks
-- that a solo config whose roles_cfg entry for the role carries a
-- parameter is refused: exit 1, the applier's prefix beside the role's
-- message.
function g.test_refused_boot_names_the_role_and_says_the_entry_must_go()
    local run = refuse_boot_run('role_boot_refused',
                                boot_config({foo = 'bar'}))
    assert_refused_boot(run, '{foo = bar}')
end

-- test_refused_boot_installs_nothing checks that the refused pass left
-- nothing behind: no apply line in the output, and a data file that
-- holds no dlm create record.
function g.test_refused_boot_installs_nothing()
    local run = refuse_boot_run('role_boot_refused_quiet',
                                boot_config({foo = 'bar'}))
    assert_refused_boot(run, '{foo = bar}')
    t.assert(fixture.count_lines(run.output, APPLIED_LOG) == 0,
             'a refused config pass must not reach apply')
    for _, needle in ipairs(DLM_RECORD_NEEDLES) do
        t.assert(not fixture.data_holds(run.dir, needle),
                 ('the data files must hold no dlm record named %s')
                 :format(needle))
    end
end

-- test_scalar_entry_refuses_the_boot_too checks that the applier
-- transports scalar entries like a table one: a numeric and a boolean
-- entry both fail the boot with the same line.
function g.test_scalar_entry_refuses_the_boot_too()
    for _, entry in ipairs({0, false}) do
        local run = refuse_boot_run(
            ('role_boot_refused_scalar_%s'):format(type(entry)),
            boot_config(entry))
        assert_refused_boot(run, tostring(entry))
    end
end

-- test_empty_entry_boots_and_validates_once checks that an entry
-- declaring no parameters is accepted on a real boot: it survives in
-- the live config, the wire surface answers, and one config pass means
-- exactly one validated line, before the apply line.
function g.test_empty_entry_boots_and_validates_once()
    local c, _ = start_boot_cluster('role_boot_empty_entry', {})
    g.empty_entry_cluster = c
    c:start()

    t.assert_equals(c.solo:eval('return require("config"):get("roles_cfg")'),
                    {[ROLE_MODULE] = {}},
                    'the empty entry must be the live config for the role')
    local has_acquire, has_release = c.solo:eval([[
        return box.func['dlm.acquire'] ~= nil,
               box.func['dlm.release'] ~= nil
    ]])
    t.assert(has_acquire, 'dlm.acquire must be registered during boot')
    t.assert(has_release, 'dlm.release must be registered during boot')

    t.assert_equals(fixture.count_log_lines(c.solo, VALIDATED_LOG), 1,
                    'one config pass must validate exactly once')
    local lines = first_log_lines_within(c.solo, {VALIDATED_LOG, APPLIED_LOG}, 5)
    t.assert(lines ~= nil and lines[VALIDATED_LOG] < lines[APPLIED_LOG],
             'the validated line must precede the applied line')
end

-- test_misspelled_entry_boots checks that an entry addressed to no
-- listed role is the core's business, not the role's: the boot stays
-- green with exactly one validated line.
function g.test_misspelled_entry_boots()
    local dir = fixture.fresh_dir('role_boot_misspelled')
    local config = boot_config()
    local entry = instance_entry(config, 'solo')
    entry.roles_cfg = {dlm = {foo = 'bar'}}
    local c = cluster:new(config, {setsearchroot = false},
                          {dir = dir, auto_cleanup = false})
    g.misspelled_cluster = c
    c:start()

    t.assert_equals(fixture.count_log_lines(c.solo, VALIDATED_LOG), 1,
                    'the unaddressed role must still validate exactly once')
    t.assert_equals(c.solo:eval('return box.func["dlm.acquire"] ~= nil'), true,
                    'an unclaimed roles_cfg entry must not disturb the boot')
end

-- test_readme_states_the_role_takes_no_parameters checks the note that
-- tells an operator why a roles_cfg entry with parameters for the role
-- breaks the boot.
function g.test_readme_states_the_role_takes_no_parameters()
    fixture.assert_installation_note()
end

-- test_core_stops_the_role_when_it_leaves_the_config checks that
-- with a live instance (KILL does not call stop()), removing the role
-- from the instance's `roles:` in the config file and reloading makes
-- the role teardown log stop's INFO line, and the reload stays clean.
-- Whether the reload is fired by the `config.reload: auto` watcher or
-- by the explicit call below is deliberately not pinned down: both
-- paths end in the same checkable state.
function g.test_core_stops_the_role_when_it_leaves_the_config()
    local c, dir = start_boot_cluster('role_boot_reload')
    g.reload_cluster = c
    c:start()

    -- The `config` module exposes get/reload (no set), so editing the
    -- file and reloading it is the way to take the role
    -- out of the live config. The watcher of `config.reload: auto` or
    -- the explicit call below — either may fire the pass; both end in
    -- the same checkable state.
    drop_role_from_config(dir)
    local reloaded, why = c.solo:eval([[
        local cfg = require('config')
        local ok, err = pcall(cfg.reload, cfg)
        return ok, ok and 'ok' or tostring(err)
    ]])
    t.assert(reloaded, ('config reload must succeed, got: %s'):format(why))

    local stopped_line = grep_log_within(c.solo, STOPPED_LOG, 5)
    t.assert(stopped_line ~= nil,
             ('the instance log must contain %q after the role leaves ' ..
              'the config'):format(STOPPED_LOG))
    t.assert(c.solo:grep_log(STOP_ERROR_LOG, math.huge) == nil,
             'the core reports stop() failures; none may occur')

    -- The instance is still alive and the role is gone from its
    -- live config; the module stopped() drops nothing, so the funcs
    -- it registered at boot are still there.
    t.assert_equals(c.solo:eval('return box.info.name'), 'solo')
    local roles = c.solo:eval('return require("config"):get().roles')
    t.assert(roles == nil or next(roles) == nil,
             ('the role must be gone from the active config, got: %s')
             :format(yaml.encode(roles or {})))
    t.assert_equals(c.solo:eval('return box.func["dlm.acquire"] ~= nil'), true,
        'stop() must not unregister anything')
end
