--- Integration tests: a real Tarantool 3 instance boots with the role
-- shipped in ./.rocks, and the role's stop() really fires when the role
-- leaves the config.
--
-- The tests are only meaningful because of the boot setup below. A
-- Tarantool 3 instance resolves a `roles:` module from: its cwd and the
-- `.rocks/share/tarantool` trees under every ancestor of the cwd, the
-- directory of `--config <file>`, and `package.setsearchroot()`. luatest
-- calls setsearchroot() with the repository root by default (the
-- `setsearchroot` option of its runners), which exposes the source-tree
-- modules to every instance it starts: without disabling it an instance
-- would load roles/dlm.lua straight from the source tree and the
-- installed copy would never be tested. So the cluster workdirs live
-- under the repository (the ancestor walk reaches ./.rocks) and
-- `setsearchroot = false` cuts the source tree off.
local t = require('luatest')
local fiber = require('fiber')
local fio = require('fio')
local yaml = require('yaml')
local cbuilder = require('luatest.cbuilder')
local cluster = require('luatest.cluster')

local g = t.group('dlm_role_boot')

-- The repository root is taken from this file's path, not from the cwd.
local this_file = debug.getinfo(1, 'S').source:sub(2)
if this_file:sub(1, 1) ~= '/' then
    this_file = fio.cwd() .. '/' .. this_file
end
local repo_root = this_file:match('^(.*)/test/integration/.*$')
if repo_root == nil then
    error(('cannot derive the repository root from %s'):format(this_file))
end

-- The module name the instance config uses and the identity the role is
-- installed under.
local ROLE_MODULE = 'roles.dlm'
local INSTANCE_NAME = 'solo'

-- An installed module shows up in debug.getinfo() as '@' followed by its
-- absolute path inside the installed tree.
local installed_role_source =
    '@' .. repo_root .. '/.rocks/share/tarantool/roles/dlm.lua'

-- The version the booted instance must report: the runner resolves it
-- from the source tree, so a version bump never needs an edit here.
local expected_version = require('dlm.version')

-- luatest's cluster writes this file (yaml.encode of the cbuilder
-- config) into the cluster dir. On 3.3.1 that file is a live storage
-- source: the instance re-reads it on config.reload(), which the stop
-- test below uses.
local CONFIG_FILE_REL = 'config.yaml'

-- The stub's INFO lines: validate(), apply() and stop() have no other
-- observable effect, and the core logs the last string when a role's
-- stop() raises.
local VALIDATED_LOG = 'role stub validated'
local APPLIED_LOG = 'role stub applied'
local STOPPED_LOG = 'role stub stopped'
local STOP_ERROR_LOG = 'Error stopping role'

-- Builds a luatest cluster for `rel_dir` under tmp/ without starting it:
-- the caller must store the cluster before starting it, so that a boot
-- dying midway is still stopped by after_all. A stale workdir would
-- keep the old storage uuid and make the boot fail for unrelated
-- reasons, hence the rmtree.
--
-- `auto_cleanup = false` because luatest auto-cleans only one cluster
-- per group while these tests need two: luatest does not fix the order
-- of test functions, so the stop test cannot assume it runs last.
local function new_cluster(rel_dir)
    local dir = repo_root .. '/tmp/cluster/' .. rel_dir
    fio.rmtree(dir)

    local config = cbuilder:new()
        :add_instance(INSTANCE_NAME, {roles = {ROLE_MODULE}})
        :config()

    local c = cluster:new(config, {setsearchroot = false},
                          {dir = dir, auto_cleanup = false})
    return c, dir
end

-- luatest's grep_log() does not wait for a pattern - its retries only
-- cover its own log marker - so the bounded wait lives here.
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

-- Same wait as grep_log_within(), but for several plain substrings at
-- once, and it returns the number of the first log line matching each
-- of them: comparing those numbers is how one learns which hook the
-- core called first. Returns nil while any pattern is still missing.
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

-- The instance entry inside the cbuilder config, wherever the topology
-- nests it (groups.<group>.replicasets.<replicaset>.instances.<name>).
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

-- Drop the role from the instance's `roles` list in the cluster's config
-- file, leaving everything else (topology, credentials, wal mode) exactly
-- as the instance booted with it. The rewrite is atomic: a file watcher
-- of `config.reload: auto` may pick the file up the moment it changes,
-- and it must never see a half-written config.
local function drop_role_from_config(dir)
    local path = dir .. '/' .. CONFIG_FILE_REL

    local file = assert(io.open(path, 'r'))
    local config = yaml.decode(assert(file:read('*a')))
    assert(file:close())

    local entry = instance_entry(config, INSTANCE_NAME)
    t.assert(entry ~= nil, ('config must define instance %s'):format(
        INSTANCE_NAME))
    t.assert_equals(entry.roles, {ROLE_MODULE})

    entry.roles = {}
    local tmp_path = path .. '.new'
    file = assert(io.open(tmp_path, 'w'))
    file:write(yaml.encode(config))
    assert(file:close())
    t.assert(os.rename(tmp_path, path) ~= nil,
             ('cannot replace %s with the new config'):format(path))
end

g.before_all(function()
    local c = new_cluster('role_boot')
    g.cluster = c
    c:start()
end)

g.after_all(function()
    for _, name in ipairs({'cluster', 'reload_cluster'}) do
        local c = g[name]
        if c ~= nil then
            -- A cluster that died during start() is a legitimate test
            -- outcome; its teardown failure must not mask it.
            pcall(c.stop, c)
            g[name] = nil
        end
    end
    fio.rmtree(repo_root .. '/tmp/cluster')
end)

-- test_instance_boots_with_the_role checks that the instance came up
-- with the role enabled: the boot setup leaves no fallback for the role
-- module, so a package that does not install it fails to boot here.
function g.test_instance_boots_with_the_role()
    t.assert_equals(g.cluster.solo:eval('return box.info.name'),
                    INSTANCE_NAME)
end

-- test_core_validates_and_applies_the_role checks that the core called
-- validate() and apply() on the role at boot: the stub's INFO lines are
-- the only trace of those calls, and the stub runs no fibers and creates
-- no spaces. The order matters as well: the role applier validates the
-- config before it applies it.
function g.test_core_validates_and_applies_the_role()
    local lines = first_log_lines_within(
        g.cluster.solo, {VALIDATED_LOG, APPLIED_LOG}, 5)
    t.assert(lines ~= nil, ('instance log must contain %q and %q')
                             :format(VALIDATED_LOG, APPLIED_LOG))
    t.assert(lines[VALIDATED_LOG] < lines[APPLIED_LOG],
             ('validate must come before apply, got lines %s and %s')
                 :format(lines[VALIDATED_LOG], lines[APPLIED_LOG]))
end

-- test_role_is_loaded_from_the_installed_tree checks that the applied
-- role is the copy installed under .rocks and not the source-tree file.
-- The expected chunk name is passed to eval as an argument, never
-- interpolated into the executed string.
function g.test_role_is_loaded_from_the_installed_tree()
    local matches, source = g.cluster.solo:eval([[
        local expected_source = ...
        local info = debug.getinfo(require('roles.dlm').apply, 'S')
        return info.source == expected_source, info.source
    ]], {installed_role_source})
    t.assert_equals(source, installed_role_source)
    t.assert(matches, 'the role must be loaded from the installed tree')
end

-- test_library_resolves_from_the_installed_tree_only checks that the
-- library is shipped together with the role. dlm/version.lua returns a
-- bare string, so there is no function to take a chunk of, and the pin
-- is instead a pair of observations: `dlm` resolves in the instance and
-- reports the runner's version string, while a module that exists only
-- in the source tree does not resolve at all. A boot setup that
-- re-exposes the source tree breaks the second observation.
function g.test_library_resolves_from_the_installed_tree_only()
    local version = g.cluster.solo:eval('return require("dlm")._VERSION')
    t.assert_equals(version, expected_version)

    local found, err = g.cluster.solo:eval([[
        local ok, why = pcall(require, 'test.unit.dlm_test')
        return ok, ok and 'ok' or tostring(why)
    ]])
    t.assert(not found,
             ('a source-tree-only module must not resolve, got: %s')
                 :format(err))
    t.assert(err:find('not found', 1, true) ~= nil,
             ('the module must be unresolvable, not merely broken: %s')
                 :format(err))
end

-- test_core_stops_the_role_when_it_leaves_the_config checks that the
-- core calls the role's stop() when the role drops out of the config.
-- Killing the process never runs stop(), so "the log has no stop error
-- after stop()" proves nothing: the check must happen on a live
-- instance - rewrite the cluster config without the role, reload it,
-- and require the stop INFO line. Whether the `config.reload: auto`
-- file watcher or the explicit reload() below fires is deliberately not
-- assumed: both paths end in the same asserted state.
function g.test_core_stops_the_role_when_it_leaves_the_config()
    local c, dir = new_cluster('role_boot_reload')
    g.reload_cluster = c
    c:start()
    local solo = c.solo

    -- The role must have been applied here first, otherwise dropping it
    -- and finding no stop line would prove nothing.
    t.assert(solo:grep_log(APPLIED_LOG, math.huge) ~= nil,
             ('instance log must contain %q'):format(APPLIED_LOG))

    -- The `config` module of 3.3.1 exposes get/reload and no set, so
    -- editing the file and reloading it is the only lever.
    drop_role_from_config(dir)
    local reloaded, why = solo:eval([[
        local cfg = require('config')
        local ok, err = pcall(cfg.reload, cfg)
        return ok, ok and 'ok' or tostring(err)
    ]])
    t.assert(reloaded, ('config reload must succeed, got: %s'):format(why))

    local line = grep_log_within(solo, STOPPED_LOG, 5)
    t.assert(line ~= nil,
             ('the instance log must contain %q after the role is dropped ' ..
              'from the config'):format(STOPPED_LOG))
    -- The core pcall-wraps stop() and logs a failure, so a clean stop is
    -- also free of that message.
    t.assert(solo:grep_log(STOP_ERROR_LOG, math.huge) == nil,
             'role stop() must not fail')

    -- The reload did not take the instance down, and the role really is
    -- gone from the active config.
    t.assert_equals(solo:eval('return box.info.name'), INSTANCE_NAME)
    local roles = solo:eval('return require("config"):get().roles')
    t.assert(roles == nil or next(roles) == nil,
             ('the role must be gone from the active config, got: %s')
                 :format(yaml.encode(roles or {})))
end
