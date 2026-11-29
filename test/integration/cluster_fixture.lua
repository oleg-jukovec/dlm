--- The fixture the integration suites share: the cluster lifecycle
--- luatest.cluster needs, the net.box helpers that pin a wire answer,
--- and the example deployments README.md documents. Suites build their
--- own topology with these; what stays here is what must stay the same
--- everywhere, starting with the documented configurations themselves.
local t = require('luatest')
local fiber = require('fiber')
local fio = require('fio')
local net_box = require('net.box')
local yaml = require('yaml')
local cluster = require('luatest.cluster')

local fixture = {}

-- The repository root comes from this file's path, not from the cwd.
local this_file = debug.getinfo(1, 'S').source:sub(2)
if this_file:sub(1, 1) ~= '/' then
    this_file = fio.cwd() .. '/' .. this_file
end
local repo_root = this_file:match('^(.*)/test/integration/.*$')
if repo_root == nil then
    error(('cannot find repository root from %s'):format(this_file))
end
fixture.repo_root = repo_root

function fixture.fresh_dir(name)
    local dir = fio.pathjoin(repo_root, 'tmp', name)
    if fio.path.exists(dir) then
        fio.rmtree(dir)
    end
    fio.mktree(dir)
    return dir
end

-- setsearchroot = false is the harness contract that keeps an instance
-- loading the installed rock rather than the source tree.
function fixture.start_cluster(name, cfg)
    local dir = fixture.fresh_dir(name)
    local c = cluster:new(cfg, {setsearchroot = false},
        {dir = dir, auto_cleanup = false})
    c:start()
    return c
end

function fixture.stop_cluster(c)
    if c ~= nil then
        pcall(c.stop, c)
    end
end

function fixture.wait_until(fn, what, timeout)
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

-- fetch_schema stays off: a granted user still cannot read _space or
-- _vspace, and net.box resolves space names inside the request, so a
-- denied select is the server's denial, not a client-side cache miss.
function fixture.connect(srv, user, password)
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

function fixture.assert_wire_error(err, kind_type, kind_code)
    t.assert_type(err, 'cdata', 'net.box must hand back a box.error')
    t.assert_equals(err.type, kind_type)
    t.assert_equals(err.code, kind_code)
end

-- call_error asserts the raised type/code and hands the error back so a
-- test can look at the message too.
function fixture.call_error(cn, name, args, kind_type, kind_code)
    local ok, err = pcall(cn.call, cn, name, args)
    t.assert(not ok, ('CALL %s must fail'):format(name))
    fixture.assert_wire_error(err, kind_type, kind_code)
    return err
end

-- timed_call keeps a CALL's answer and its wall time together.
function fixture.timed_call(cn, name, args)
    local started = fiber.time()
    local ok, res = pcall(cn.call, cn, name, args)
    local finished = fiber.time()
    return {ok = ok, res = res, elapsed = finished - started, finished = finished}
end

-- count_log_lines counts the lines of an instance log holding a fixed
-- substring. A line must be counted, not just found: a line one phase
-- wrote must not be mistaken for one a later phase wrote.
function fixture.count_log_lines(srv, needle)
    local count = 0
    local file = assert(io.open(srv.log_file, 'r'))
    for line in file:lines() do
        if line:find(needle, 1, true) then
            count = count + 1
        end
    end
    assert(file:close())
    return count
end

-- registration_passes counts the role's registration lines in an
-- instance log. One line per pass makes a pass the role had no reason to
-- run visible even when the schema already looked right.
function fixture.registration_passes(srv)
    return fixture.count_log_lines(srv, 'dlm role applied on the RW instance')
end

-- names_a_solo_instance tells whether a decoded config declares an
-- instance named `solo` anywhere below `groups`.
local function names_a_solo_instance(cfg)
    if type(cfg) ~= 'table' or type(cfg.groups) ~= 'table' then
        return false
    end
    for _, group in pairs(cfg.groups) do
        if type(group) == 'table' then
            for _, replicaset in pairs(group.replicasets or {}) do
                if type(replicaset) == 'table'
                    and (replicaset.instances or {}).solo ~= nil then
                    return true
                end
            end
        end
    end
    return false
end

-- fenced_yaml_blocks decodes every fenced YAML block of README.md and
-- returns the ones `accepts` accepts, in document order. One scanner for
-- all the documented examples, so a fix to it lands at once.
local function fenced_yaml_blocks(accepts)
    local file = assert(io.open(fio.pathjoin(repo_root, 'README.md'), 'r'))
    local lines = file:read('*a'):split('\n')
    assert(file:close())

    local found, block = {}, nil
    for _, line in ipairs(lines) do
        if block == nil and line:match('^```yaml%s*$') then
            block = {}
        elseif line:match('^```%s*$') then
            if block ~= nil then
                local cfg = yaml.decode(table.concat(block, '\n'))
                block = nil
                if accepts(cfg) then
                    found[#found + 1] = cfg
                end
            end
        elseif block ~= nil then
            block[#block + 1] = line
        end
    end
    return found
end

-- declares_expirationd_task tells whether a decoded config declares a
-- `roles.expirationd` task in top-level roles_cfg, the marker of the
-- garbage-collection pairing. It is indifferent to where the block's
-- `roles:` entries sit, and requiring a `groups` key keeps a snippet of a
-- section out of the extraction.
local function declares_expirationd_task(cfg)
    if type(cfg) ~= 'table' or type(cfg.groups) ~= 'table'
        or type(cfg.roles_cfg) ~= 'table' then
        return false
    end
    local task_conf = cfg.roles_cfg['roles.expirationd']
    return type(task_conf) == 'table' and next(task_conf) ~= nil
end

-- single_node_example returns the single fenced YAML block of README.md
-- that names instance `solo`. A suite that cannot find exactly one such
-- block has no documented configuration to test, so it fails here
-- rather than inventing one.
function fixture.single_node_example()
    local found = fenced_yaml_blocks(names_a_solo_instance)
    t.assert_equals(#found, 1,
                    'README.md must hold exactly one fenced YAML example naming instance `solo`')
    return found[1]
end

-- declares_three_instances tells whether a decoded config declares
-- exactly three instances below `groups` and carries no
-- garbage-collection task, which the pairing block does.
local function declares_three_instances(cfg)
    if declares_expirationd_task(cfg) then
        return false
    end
    local count = 0
    for _, group in pairs(type(cfg) == 'table' and cfg.groups or {}) do
        for _, replicaset in pairs(type(group) == 'table' and group.replicasets or {}) do
            if type(replicaset) == 'table' then
                for _ in pairs(replicaset.instances or {}) do
                    count = count + 1
                end
            end
        end
    end
    return count == 3
end

-- replicaset_example returns the single fenced YAML block of README.md
-- declaring exactly three instances below `groups`, other than the one
-- that configures the expirationd GC task. A suite that cannot find
-- exactly one such block has no documented replicaset to test, so it
-- fails here rather than inventing one. The example names no instance
-- `solo`, so the two extractions never pick the same block.
function fixture.replicaset_example()
    local found = fenced_yaml_blocks(declares_three_instances)
    t.assert_equals(#found, 1,
                    'README.md must hold exactly one three-instance example with no expirationd task')
    return found[1]
end

-- gc_example returns the documented pairing: the unique fenced YAML block
-- of README.md declaring a `roles.expirationd` task, so the suite boots
-- exactly what README shows.
function fixture.gc_example()
    local found = fenced_yaml_blocks(declares_expirationd_task)
    t.assert_equals(#found, 1,
                    'README.md must hold exactly one fenced YAML example with a roles.expirationd task')
    return found[1]
end

-- add_harness_superuser appends the one entry the example-booted
-- fixtures are allowed to add. The luatest harness consoles a
-- config-booted instance over IPROTO eval as its own `client`/`secret`
-- superuser, and such an instance creates no superuser when the config
-- names none. The documented examples declare no superuser on purpose:
-- they need no eval, and EXECUTE on the two stored procedures is all a
-- CALLer needs.
function fixture.add_harness_superuser(cfg)
    cfg.credentials = cfg.credentials or {}
    cfg.credentials.users = cfg.credentials.users or {}
    cfg.credentials.users.client = {
        password = 'secret',
        roles = {'super'},
    }
    return cfg
end

return fixture
