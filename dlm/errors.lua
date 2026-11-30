--- The six error kinds the dlm service raises, plus the two helpers
--- over them.
---
--- Every error carries a `type` string and a numeric `code`. The
--- `type` is the contract. The `code` is dlm's own ordinal, counted up
--- from one in a scheme the core does not take part in, assigned once
--- here and stable from then on: nobody should read one as a core error
--- number. ILLEGAL_PARAMS is the one number taken from the core
--- namespace, the value of box.error.ILLEGAL_PARAMS. Even there the
--- two never meet: what the core raises under that name carries a core
--- `type` string, and the core has no constant under any of the other
--- five names, so no core error and no dlm kind ever share the pair
--- errors.is matches on. Classify by `type`, never by `code`.
---
--- `box.error.new({type = ..., code = ..., message = ...})` keeps
--- both `type` and `code` across IPROTO, so the same kind tables
--- serve the in-process surface and the wire procedures. Messages are
--- for humans and may change.
local metrics = require('dlm.metrics')

local errors = {}

-- One ordinal per kind, counted up from one. They are tags inside the
-- error payload, not classification keys. Only ILLEGAL_PARAMS reaches
-- for the core namespace, and it takes the core's own constant of that
-- name rather than inventing a number the core would read differently.
local ILLEGAL_PARAMS_CODE = box.error.ILLEGAL_PARAMS
local IN_USE_CODE = 2
local NOT_FOUND_CODE = 3
local STALE_TOKEN_CODE = 4
local NOT_INITIALIZED_CODE = 5
local READ_ONLY_CODE = 6

errors.ILLEGAL_PARAMS = {type = 'ILLEGAL_PARAMS', code = ILLEGAL_PARAMS_CODE}
errors.IN_USE = {type = 'IN_USE', code = IN_USE_CODE}
errors.NOT_FOUND = {type = 'NOT_FOUND', code = NOT_FOUND_CODE}
errors.STALE_TOKEN = {type = 'STALE_TOKEN', code = STALE_TOKEN_CODE}
errors.NOT_INITIALIZED = {type = 'NOT_INITIALIZED', code = NOT_INITIALIZED_CODE}
errors.READ_ONLY = {type = 'READ_ONLY', code = READ_ONLY_CODE}

-- errors.new raises: the service reports every wrong outcome as an
-- error, never as a second return value. It is the single funnel of
-- the six kinds, which is where a raised kind is accounted.
function errors.new(kind, message)
    metrics.error(kind)
    error(box.error.new({
        type = kind.type,
        code = kind.code,
        message = message,
    }))
end

-- errors.is classifies a raised or wire-received error against a
-- kind. It is false for a foreign error (even one with a similar
-- name), for a plain value, for nil, and it never touches a value
-- whose type cannot carry the fields.
function errors.is(err, kind)
    if err == nil or type(kind) ~= 'table' then
        return false
    end
    -- box.error objects are cdata carrying `type` and `code`; a Lua
    -- table error may carry the same fields. Strings, numbers and
    -- booleans are refused without being indexed.
    if type(err) ~= 'cdata' and type(err) ~= 'table' then
        return false
    end
    return err.type == kind.type and err.code == kind.code
end

return errors
