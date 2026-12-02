--- The dependency boundary to the metrics module: dlm's published
--- answers stay themselves when the module is absent, when its registry
--- refuses the catalog, when its collectors raise on a bump, and when it
--- predates collector labels. This file holds the tree's only fake: a
--- stand-in for the third-party metrics module installed at the loader
--- level, because no booted Tarantool can be made to lack its built-in
--- one. The stand-in records what dlm asked it for, which is a black-box
--- observation of that boundary; it never answers for dlm.
---
--- Pure Lua: no box.cfg, so the accounting point these groups reach is
--- the raise of an argument refusal. The four lock counters are pinned
--- against a working module on a booted cluster.
local t = require('luatest')

local contract = require('test.unit.contract_fixture')

-- The dlm modules a group reloads so that its first require binds to the
-- stand-in.
local DLM_MODULES = {'dlm', 'dlm.core', 'dlm.errors', 'dlm.metrics'}

-- An out-of-contract acquire is the published answer these groups drive:
-- it raises with no storage at all.
local OUT_OF_CONTRACT = {'k', 0}

-- reload_dlm unloads dlm's modules and hands back a restorer that puts
-- the instances the rest of the suite keeps using back in place.
local function reload_dlm()
    local saved = {}
    for _, name in ipairs(DLM_MODULES) do
        saved[name] = package.loaded[name]
        package.loaded[name] = nil
    end
    return function()
        for _, name in ipairs(DLM_MODULES) do
            package.loaded[name] = saved[name]
        end
    end
end

-- stand_in answers where the metrics module answers and keeps a ledger:
-- the collectors dlm asked it to create, with their kinds and declared
-- labels, the bumps that reached them, and how many times dlm looked the
-- module up. `version` is what the stand-in reports as its own, and
-- `broken` is where it refuses: at creating a collector or at a bump.
local function stand_in(version, broken)
    local ledger = {created = {}, bumps = {}, entries = 0, callbacks = 0}

    local module = {_VERSION = version}

    local function create(kind, name, help, labels)
        if broken == 'create' then
            error('the stand-in refuses to create a collector')
        end
        ledger.created[name] = {kind = kind, help = help, labels = labels}
        ledger.entries = ledger.entries + 1
        local collector = {}
        function collector.inc(_, delta, label_pairs)
            if broken == 'inc' then
                error('the stand-in refuses a bump')
            end
            local key = name
            if label_pairs ~= nil and label_pairs.type ~= nil then
                key = name .. '{' .. tostring(label_pairs.type) .. '}'
            end
            ledger.bumps[key] = (ledger.bumps[key] or 0) + delta
        end
        function collector.set(_, value)
            ledger.bumps[name] = value
        end
        return collector
    end

    function module.counter(name, help, _, labels)
        return create('counter', name, help, labels)
    end
    function module.gauge(name, help, _, labels)
        return create('gauge', name, help, labels)
    end
    function module.register_callback(_)
        ledger.callbacks = ledger.callbacks + 1
    end

    return module, ledger
end

-- installed_dlm loads the dlm surface against whatever the loader holds
-- for the metrics module.
local function installed_dlm()
    return require('dlm')
end

-- refusal runs one out-of-contract acquire against dlm and hands back the
-- answer it raised.
local function refusal(dlm)
    return contract.raised_kind(dlm.acquire, unpack(OUT_OF_CONTRACT, 1, 2))
end

-- created_count answers how many distinct collectors dlm asked the
-- stand-in to create.
local function created_count(ledger)
    local count = 0
    for _ in pairs(ledger.created) do
        count = count + 1
    end
    return count
end

-- labeled_bump_keys lists the entries the stand-in saw bumped, with the
-- label set collapsed away, so an answer can name which entries moved.
local function labeled_bump_keys(ledger)
    local keys = {}
    for key in pairs(ledger.bumps) do
        keys[key:match('^[%w_]+')] = true
    end
    local names = {}
    for name in pairs(keys) do
        names[#names + 1] = name
    end
    table.sort(names)
    return names
end

-- error_bumps answers how many times the stand-in saw the raised kind
-- accounted under its own label.
local function error_bumps(ledger, kind)
    return ledger.bumps['dlm_errors_total{' .. kind.type .. '}'] or 0
end

local absent = t.group('dlm_metrics_absent_module')
local no_registry = t.group('dlm_metrics_refusing_registry')
local raising = t.group('dlm_metrics_raising_collectors')
local unlabeled = t.group('dlm_metrics_unlabeled_module')
local no_version = t.group('dlm_metrics_unparsable_version')
local refusing_version = t.group('dlm_metrics_refusing_version')
local labeled = t.group('dlm_metrics_labeled_module')

-- The module lookup is refused: no booted Tarantool lacks its built-in
-- metrics module, so the refusal is a loader that answers the lookup and
-- then raises.
local refusals
local restore_absent_metrics
local restore_absent_dlm

absent.before_all(function()
    refusals = 0
    table.insert(package.loaders, 1, function(name)
        if name ~= 'metrics' then
            return nil
        end
        refusals = refusals + 1
        return function()
            error('the loader refuses the metrics module', 0)
        end
    end)
    restore_absent_metrics = package.loaded['metrics']
    package.loaded['metrics'] = nil
    restore_absent_dlm = reload_dlm()
end)

absent.after_all(function()
    restore_absent_dlm()
    package.loaded['metrics'] = restore_absent_metrics
    table.remove(package.loaders, 1)
end)

-- test_an_absent_module_is_looked_up_once checks that the service asks
-- the loader for the module once, however many accounting points run.
function absent.test_an_absent_module_is_looked_up_once()
    local dlm = installed_dlm()
    refusal(dlm)
    refusal(dlm)
    t.assert_equals(refusals, 1, 'one module search per process, not one per point')
end

-- test_an_absent_module_leaves_the_answer_intact checks that a refused
-- lookup changes no verdict: the argument refusal is still DLM's own.
function absent.test_an_absent_module_leaves_the_answer_intact()
    local dlm = installed_dlm()
    contract.assert_illegal(dlm.acquire, unpack(OUT_OF_CONTRACT, 1, 2))
end

-- The module loads, but creating a collector raises.
local registry_ledger
local restore_registry_metrics
local restore_registry_dlm

no_registry.before_all(function()
    local module, ledger = stand_in('1.6.1', 'create')
    registry_ledger = ledger
    restore_registry_metrics = package.loaded['metrics']
    package.loaded['metrics'] = module
    restore_registry_dlm = reload_dlm()
end)

no_registry.after_all(function()
    restore_registry_dlm()
    package.loaded['metrics'] = restore_registry_metrics
end)

-- test_a_refusing_registry_leaves_the_answer_intact checks that a module
-- which cannot create its catalog still lets the refusal raise as itself.
function no_registry.test_a_refusing_registry_leaves_the_answer_intact()
    local dlm = installed_dlm()
    contract.assert_illegal(dlm.acquire, unpack(OUT_OF_CONTRACT, 1, 2))
end

-- test_a_refusing_registry_keeps_nothing_registered checks that the
-- failed pass leaves the stand-in with neither a collector nor a bump.
function no_registry.test_a_refusing_registry_keeps_nothing_registered()
    local dlm = installed_dlm()
    refusal(dlm)
    t.assert_equals(next(registry_ledger.created), nil, 'no collector was created')
    t.assert_equals(next(registry_ledger.bumps), nil, 'no bump reached the module')
end

-- The module creates its collectors, but a collector raises on a bump.
local raising_ledger
local restore_raising_metrics
local restore_raising_dlm

raising.before_all(function()
    local module, ledger = stand_in('1.6.1', 'inc')
    raising_ledger = ledger
    restore_raising_metrics = package.loaded['metrics']
    package.loaded['metrics'] = module
    restore_raising_dlm = reload_dlm()
end)

raising.after_all(function()
    restore_raising_dlm()
    package.loaded['metrics'] = restore_raising_metrics
end)

-- test_raising_collectors_leave_the_answer_intact checks that a bump
-- which raises reaches neither the accounting hook nor the caller.
function raising.test_raising_collectors_leave_the_answer_intact()
    local dlm = installed_dlm()
    contract.assert_illegal(dlm.acquire, unpack(OUT_OF_CONTRACT, 1, 2))
end

-- test_raising_collectors_register_without_a_bump checks that dlm still
-- asked for the whole catalog and that no bump landed.
function raising.test_raising_collectors_register_without_a_bump()
    local dlm = installed_dlm()
    refusal(dlm)
    t.assert_equals(created_count(raising_ledger), 6, 'the six collectors were asked for')
    t.assert_equals(next(raising_ledger.bumps), nil, 'no bump reached a collector')
end

-- The module loads and works, and reports something below the 1.4.0
-- floor for declared collector labels.
local unlabeled_ledger
local restore_unlabeled_metrics
local restore_unlabeled_dlm

unlabeled.before_all(function()
    local module, ledger = stand_in('1.2.0')
    unlabeled_ledger = ledger
    restore_unlabeled_metrics = package.loaded['metrics']
    package.loaded['metrics'] = module
    restore_unlabeled_dlm = reload_dlm()
end)

unlabeled.after_all(function()
    restore_unlabeled_dlm()
    package.loaded['metrics'] = restore_unlabeled_metrics
end)

-- test_an_unlabeled_module_is_asked_for_five_entries checks that below
-- the label floor dlm asks for the five unlabeled entries and not for
-- the error counter.
function unlabeled.test_an_unlabeled_module_is_asked_for_five_entries()
    local dlm = installed_dlm()
    refusal(dlm)
    t.assert_equals(created_count(unlabeled_ledger), 5, 'the five unlabeled entries were asked for')
    t.assert(unlabeled_ledger.created['dlm_errors_total'] == nil,
             'the labeled entry was never asked for')
end

-- test_an_unlabeled_module_leaves_the_answer_intact checks that a module
-- below the label floor changes no verdict.
function unlabeled.test_an_unlabeled_module_leaves_the_answer_intact()
    local dlm = installed_dlm()
    contract.assert_illegal(dlm.acquire, unpack(OUT_OF_CONTRACT, 1, 2))
end

-- The module reports something that is not a version at all, which only
-- a stand-in can do.
local no_version_ledger
local restore_no_version_metrics
local restore_no_version_dlm

no_version.before_all(function()
    local module, ledger = stand_in('scm-1')
    no_version_ledger = ledger
    restore_no_version_metrics = package.loaded['metrics']
    package.loaded['metrics'] = module
    restore_no_version_dlm = reload_dlm()
end)

no_version.after_all(function()
    restore_no_version_dlm()
    package.loaded['metrics'] = restore_no_version_metrics
end)

-- test_an_unparsable_version_is_asked_for_five_entries checks that a
-- module whose version does not read as major.minor is treated as
-- predating labels.
function no_version.test_an_unparsable_version_is_asked_for_five_entries()
    local dlm = installed_dlm()
    refusal(dlm)
    t.assert_equals(created_count(no_version_ledger), 5, 'the five unlabeled entries were asked for')
    t.assert(no_version_ledger.created['dlm_errors_total'] == nil,
             'the labeled entry was never asked for')
end

-- test_an_unparsable_version_leaves_the_answer_intact checks that reading
-- the version changes no verdict.
function no_version.test_an_unparsable_version_leaves_the_answer_intact()
    local dlm = installed_dlm()
    contract.assert_illegal(dlm.acquire, unpack(OUT_OF_CONTRACT, 1, 2))
end

-- The module answers its own version read with an error, which only a
-- stand-in can do: the refusal must land as "predating labels", never as
-- an error reaching the caller.
local refusing_ledger
local refusing_read
local restore_refusing_metrics
local restore_refusing_dlm

refusing_version.before_all(function()
    local module, ledger = stand_in(nil)
    refusing_ledger = ledger
    setmetatable(module, {__index = function(_, key)
        if key == '_VERSION' then
            refusing_read = (refusing_read or 0) + 1
            error('the stand-in refuses the version read', 0)
        end
    end})
    restore_refusing_metrics = package.loaded['metrics']
    package.loaded['metrics'] = module
    restore_refusing_dlm = reload_dlm()
end)

refusing_version.after_all(function()
    restore_refusing_dlm()
    package.loaded['metrics'] = restore_refusing_metrics
end)

-- test_a_refusing_version_read_is_asked_for_five_entries checks that the
-- refusal is answered as predating labels.
function refusing_version.test_a_refusing_version_read_is_asked_for_five_entries()
    local dlm = installed_dlm()
    refusal(dlm)
    t.assert_equals(created_count(refusing_ledger), 5, 'the five unlabeled entries were asked for')
    t.assert(refusing_read ~= nil, 'the version read was attempted')
end

-- test_a_refusing_version_read_leaves_the_answer_intact checks that the
-- refused read never reaches the caller.
function refusing_version.test_a_refusing_version_read_leaves_the_answer_intact()
    local dlm = installed_dlm()
    contract.assert_illegal(dlm.acquire, unpack(OUT_OF_CONTRACT, 1, 2))
end

-- The module loads, works and declares collector labels whatever the
-- build ships, so this is the only group that pins the labeled accounting
-- on every build.
local labeled_ledger
local restore_labeled_metrics
local restore_labeled_dlm

labeled.before_all(function()
    local module, ledger = stand_in('1.6.1')
    labeled_ledger = ledger
    restore_labeled_metrics = package.loaded['metrics']
    package.loaded['metrics'] = module
    restore_labeled_dlm = reload_dlm()
end)

labeled.after_all(function()
    restore_labeled_dlm()
    package.loaded['metrics'] = restore_labeled_metrics
end)

-- test_a_labeled_module_is_asked_for_the_error_counter checks that dlm
-- asks a module able to declare labels for the sixth entry, with the one
-- label set the catalog declares.
function labeled.test_a_labeled_module_is_asked_for_the_error_counter()
    local dlm = installed_dlm()
    refusal(dlm)
    t.assert_equals(created_count(labeled_ledger), 6, 'the six collectors were asked for')
    local asked = labeled_ledger.created['dlm_errors_total']
    t.assert_equals(asked.labels, {'type'}, 'the error counter carries the type label')
end

-- test_a_labeled_module_accounts_the_raised_kind checks that one answer
-- lands once under the raised kind own label and moves nothing else.
function labeled.test_a_labeled_module_accounts_the_raised_kind()
    local dlm = installed_dlm()
    local errors = require('dlm.errors')
    local raised = error_bumps(labeled_ledger, errors.ILLEGAL_PARAMS)
    refusal(dlm)
    t.assert_equals(error_bumps(labeled_ledger, errors.ILLEGAL_PARAMS), raised + 1,
                    'one answer lands under the raised kind own label')
    t.assert_equals(labeled_bump_keys(labeled_ledger), {'dlm_errors_total'},
                    'a raised kind moves the error counter and nothing else')
end

-- test_a_labeled_module_leaves_the_answer_intact checks that the labeled
-- entry changes no verdict either.
function labeled.test_a_labeled_module_leaves_the_answer_intact()
    local dlm = installed_dlm()
    contract.assert_illegal(dlm.acquire, unpack(OUT_OF_CONTRACT, 1, 2))
end
