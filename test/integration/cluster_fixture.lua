--- The fixture the integration suites share: the cluster lifecycle
--- luatest.cluster needs, the net.box helpers that pin a wire answer,
--- and the example deployments README.md documents. Suites build their
--- own topology with these; what stays here is what must stay the same
--- everywhere, starting with the documented configurations themselves.
--- A documented block is the tested configuration: a suite boots the block
--- its selector finds, so editing that block changes what the suite
--- verifies. The expirationd task declaration is the marker that tells the
--- two three-instance blocks apart, so moving it moves a block between the
--- selectors. The examples declare no superuser, because a CALLer needs only
--- EXECUTE on the two stored procedures; the fixture appends luatest's own
--- superuser for the harness console and changes nothing else. Each example
--- declares its own listen ports: ports are host-global and every cluster
--- boots through this fixture, so a copied port range would make two
--- examples fight over one port.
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

-- ro_answer hands back box.info.ro as a text verdict, so a pin states
-- the exact signal it expects ('true', 'false') rather than a bare value
-- a log line or a missing flag could also satisfy.
function fixture.ro_answer(srv)
    return tostring(srv:eval('return box.info.ro'))
end

-- find_rw waits for exactly one writable, elected instance among the
-- servers handed in and returns it.
function fixture.find_rw(servers, timeout)
    local rw
    fixture.wait_until(function()
        rw = nil
        local writable = 0
        for _, srv in ipairs(servers) do
            if fixture.ro_answer(srv) == 'false' then
                rw = srv
                writable = writable + 1
            end
        end
        return writable == 1
    end, 'exactly one of the instances to be elected RW', timeout)
    return rw
end

-- followers_of lists the servers that are not the one handed in: after
-- an election that is the follower set, and after a kill the survivors.
function fixture.followers_of(servers, except)
    local others = {}
    for _, srv in ipairs(servers) do
        if srv ~= except then
            others[#others + 1] = srv
        end
    end
    return others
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

-- The halves dlm owns: every kind the service raises carries the prefix
-- and a code built on this base, and no core answer may carry either.
-- Kept here rather than read from the module so a wire answer is checked
-- against the contract and not against the code under test.
local DLM_TYPE_PREFIX = 'DLM_'
local DLM_CODE_BASE = 0x444C4D

-- fixture.assert_dlm_pair checks that a published pair is dlm's own: a
-- prefixed name and a number in the range above the base. It is what
-- makes "no dlm verdict anywhere in the suites answers with a name or a
-- number the core could mean" a property of every assertion rather than
-- of one.
function fixture.assert_dlm_pair(kind_type, kind_code)
    t.assert_type(kind_type, 'string', 'a dlm kind names its type')
    t.assert(kind_type:sub(1, #DLM_TYPE_PREFIX) == DLM_TYPE_PREFIX,
             ('a dlm type carries the %q prefix, got %s')
             :format(DLM_TYPE_PREFIX, tostring(kind_type)))
    t.assert(kind_code > DLM_CODE_BASE and kind_code <= DLM_CODE_BASE + 64,
             ('a dlm code sits in the range above %d, got %s')
             :format(DLM_CODE_BASE, tostring(kind_code)))
end

-- fixture.assert_wire_error checks a wire answer against a dlm kind.
function fixture.assert_wire_error(err, kind_type, kind_code)
    t.assert_type(err, 'cdata', 'net.box must hand back a box.error')
    t.assert_equals(err.type, kind_type)
    t.assert_equals(err.code, kind_code)
    fixture.assert_dlm_pair(kind_type, kind_code)
end

-- fixture.assert_core_error checks a wire answer the core decided itself:
-- the core keeps its own class name and its own number, and neither half
-- is one dlm claims, so the core refusal cannot be read as a dlm verdict
-- nor the reverse.
function fixture.assert_core_error(err, core_type, core_code)
    t.assert_type(err, 'cdata', 'net.box must hand back a box.error')
    t.assert_equals(err.type, core_type)
    t.assert_equals(err.code, core_code)
    t.assert(not core_type:find(DLM_TYPE_PREFIX, 1, true),
             ('a core type name carries no dlm prefix, got %s'):format(core_type))
    t.assert(core_code < DLM_CODE_BASE,
             ('a core error number sits below the dlm base %d, got %s')
             :format(DLM_CODE_BASE, tostring(core_code)))
end

-- call_error asserts the raised type/code and hands the error back so a
-- test can look at the message too.
function fixture.call_error(cn, name, args, kind_type, kind_code)
    local ok, err = pcall(cn.call, cn, name, args)
    t.assert(not ok, ('CALL %s must fail'):format(name))
    fixture.assert_wire_error(err, kind_type, kind_code)
    return err
end

-- call_core_error is the same probe for an answer the core itself
-- decided rather than one of dlm's kinds.
function fixture.call_core_error(cn, name, args, core_type, core_code)
    local ok, err = pcall(cn.call, cn, name, args)
    t.assert(not ok, ('CALL %s must fail'):format(name))
    fixture.assert_core_error(err, core_type, core_code)
    return err
end

-- timed_call keeps a CALL's answer and its wall time together.
function fixture.timed_call(cn, name, args)
    local started = fiber.time()
    local ok, res = pcall(cn.call, cn, name, args)
    local finished = fiber.time()
    return {ok = ok, res = res, elapsed = finished - started, finished = finished}
end

-- acquire_verdict runs one CALL of dlm.acquire and hands the verdict
-- back as a value: the carried token of a grant, or the published type
-- of the dlm kind that refused it. Token and kind type never look alike,
-- so a fencing pin reads as one comparison. The options are varargs, so a
-- wire NULL stays an argument rather than turning into an absence.
function fixture.acquire_verdict(cn, name, ttl, ...)
    local ok, res = pcall(cn.call, cn, 'dlm.acquire', {name, ttl, ...})
    if ok then
        return res.token
    end
    return res.type
end

-- release_verdict is the same shape for dlm.release: 'released' for a
-- release that went through, the published type of the kind otherwise.
function fixture.release_verdict(cn, name, token)
    local ok, res = pcall(cn.call, cn, 'dlm.release', {name, token})
    if ok then
        return 'released'
    end
    return res.type
end

-- observations lists what an instance's metrics module reports, with the
-- collect callbacks run so a gauge samples the instance as an exporter
-- samples it. Values travel as text: a metrics value is a number on one
-- build and a cdata on another.
local function observations(srv)
    return srv:eval([[
        local found = {}
        for _, observation in ipairs(require('metrics').collect({invoke_callbacks = true})) do
            if observation.metric_name:find('^dlm_') ~= nil then
                found[#found + 1] = {
                    name = observation.metric_name,
                    value = tostring(observation.value),
                    labels = observation.label_pairs ~= nil and
                        (function()
                            local named = {}
                            for label_name, label_value in pairs(observation.label_pairs) do
                                named[#named + 1] = ('%s=%s'):format(label_name, label_value)
                            end
                            table.sort(named)
                            return table.concat(named, ',')
                        end)() or nil,
                }
            end
        end
        table.sort(found, function(a, b)
            return (a.name .. tostring(a.labels)) < (b.name .. tostring(b.labels))
        end)
        return found
    ]])
end

-- gauge_value reads one unlabeled published metrics entry off an instance.
-- The harness labels every entry it exports, so an entry dlm publishes
-- without labels carries the instance labels and nothing else.
function fixture.gauge_value(srv, name)
    for _, observation in ipairs(observations(srv)) do
        if observation.name == name then
            return tonumber(observation.value)
        end
    end
end

-- task_stats hands back what an expirationd task of this instance
-- reports about itself, or nil while it holds no state.
function fixture.task_stats(srv, task)
    return srv:eval('return require("expirationd").stats(...)', {task})
end

-- read_file returns the whole content of a file.
function fixture.read_file(path)
    local file = assert(io.open(path, 'r'))
    local content = file:read('a')
    assert(file:close())
    return content
end

-- count_lines counts the lines of a text holding a fixed substring.
function fixture.count_lines(text, needle)
    local count = 0
    for _, line in ipairs(text:split('\n')) do
        if line:find(needle, 1, true) then
            count = count + 1
        end
    end
    return count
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

-- README names the rule that the role takes no configuration
-- parameters next to the point where it is enabled.
function fixture.assert_installation_note()
    t.assert_str_contains(fixture.read_file(fio.pathjoin(repo_root, 'README.md')),
                          'no configuration parameters',
                          'README must state that the role takes no config')
end

-- fenced_yaml_blocks decodes every fenced YAML block of README.md and
-- returns the ones `accepts` accepts, in document order. One scanner for
-- all the documented examples, so a fix to it lands at once.
local function fenced_yaml_blocks(accepts)
    local lines = fixture.read_file(fio.pathjoin(repo_root, 'README.md'))
        :split('\n')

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
