--- Unit tests for dlm/errors.lua: the kind table, the raising
--- constructor, and the classifier.
---
--- Pure Lua: box.error works before box.cfg here, and it is the same
--- object stored-function bodies and unit tests share.
local t = require('luatest')

local errors = require('dlm.errors')

local g = t.group('dlm_errors')

-- test_kinds_carry_type_and_code checks that every kind is a plain
-- table naming its type, and that the codes are dlm's own ordinals:
-- one distinct number per kind, counting up from the core
-- ILLEGAL_PARAMS constant.
function g.test_kinds_carry_type_and_code()
    local expected = {
        ILLEGAL_PARAMS = {'ILLEGAL_PARAMS', 1},
        IN_USE = {'IN_USE', 2},
        NOT_FOUND = {'NOT_FOUND', 3},
        STALE_TOKEN = {'STALE_TOKEN', 4},
        NOT_INITIALIZED = {'NOT_INITIALIZED', 5},
        READ_ONLY = {'READ_ONLY', 6},
    }
    local seen = {}
    for kind_name, pair in pairs(expected) do
        local kind = errors[kind_name]
        t.assert_type(kind, 'table', ('kind %s must exist'):format(kind_name))
        t.assert_equals(kind.type, pair[1], kind_name .. '.type')
        t.assert_equals(kind.code, pair[2], kind_name .. '.code')
        t.assert(seen[kind.code] == nil,
                 ('codes must be distinct: %s and %s share %s')
                 :format(seen[kind.code] or '', kind_name, tostring(kind.code)))
        seen[kind.code] = kind_name
    end
    t.assert_equals(errors.ILLEGAL_PARAMS.code, box.error.ILLEGAL_PARAMS,
                    'ILLEGAL_PARAMS must carry the core constant')
end

-- test_new_raises_is_classifiable_error checks that errors.new raises
-- an object errors.is maps back to the very kind, message attached,
-- and that no kind classifies as any other kind.
function g.test_new_raises_is_classifiable_error()
    for kind_name, kind in pairs(errors) do
        if type(kind) == 'table' then
            local ok, err = pcall(errors.new, kind, 'boom ' .. kind_name)
            t.assert(not ok, ('errors.new(%s) must raise'):format(kind_name))
            t.assert_equals(err.type, kind.type)
            t.assert_equals(err.code, kind.code)
            t.assert(err.message:find('boom', 1, true) ~= nil)
            t.assert(errors.is(err, kind),
                     ('errors.is must classify a raised %s'):format(kind_name))
            for other_name, other in pairs(errors) do
                if other ~= kind then
                    t.assert(not errors.is(err, other),
                             ('a raised %s must not classify as %s')
                             :format(kind_name, other_name))
                end
            end
        end
    end
end

-- test_core_rejections_classify_as_no_dlm_kind_at_all checks the one
-- place where dlm's numbering touches the core: ILLEGAL_PARAMS carries
-- the value of box.error.ILLEGAL_PARAMS. What the core raises under
-- that name is its own, type string included, and a missing space or
-- function is refused with a core type name too, so no core error ever
-- classifies as a dlm kind and a borrowed number never claims one.
function g.test_core_rejections_classify_as_no_dlm_kind_at_all()
    local core_illegal_params = box.error.new(box.error.ILLEGAL_PARAMS,
                                              'raised by the core')
    local core_rejections = {core_illegal_params}
    for _, probe in ipairs({
        function() box.space.definitely_not_there:select{} end,
        function() box.func.definitely_not_there:call{} end,
    }) do
        local ok, err = pcall(probe)
        t.assert(not ok, 'the core must reject its own missing object')
        core_rejections[#core_rejections + 1] = err
    end
    for _, core_err in ipairs(core_rejections) do
        t.assert_type(core_err.type, 'string',
                      'a core rejection carries its own type name')
        for kind_name, kind in pairs(errors) do
            if type(kind) == 'table' then
                t.assert(not errors.is(core_err, kind),
                         ('a core %s error must not classify as %s')
                         :format(core_err.type, kind_name))
            end
        end
    end
    -- The number is shared, the name is not, and the name is what
    -- errors.is matches on.
    t.assert(core_illegal_params.type ~= errors.ILLEGAL_PARAMS.type,
             'the core and dlm must name the shared number differently')
end

-- test_is_false_for_foreign_and_junk checks that a core error with a
-- similar name, and any plain value, classify as false.
function g.test_is_false_for_foreign_and_junk()
    local ok, foreign = pcall(error,
                              box.error.new({box.error.ILLEGAL_PARAMS, 'foreign'}))
    t.assert(not ok)
    t.assert(not errors.is(foreign, errors.ILLEGAL_PARAMS),
             ('a core %s error must not classify as dlm ILLEGAL_PARAMS')
             :format(foreign.type))
    t.assert(not errors.is('a string', errors.IN_USE))
    t.assert(not errors.is(nil, errors.IN_USE))
    t.assert(not errors.is(42, errors.IN_USE))
    t.assert(not errors.is(true, errors.IN_USE))
    t.assert(not errors.is({}, errors.IN_USE))
end
