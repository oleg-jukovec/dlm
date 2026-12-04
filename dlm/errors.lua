--- The six error kinds the dlm service raises, plus the two helpers
--- over them.
---
--- Each kind is one table carrying both halves of its pair, so a caller
--- that has to name, check or label an answer reads the string and the
--- number from dlm instead of restating one it typed itself.
---
--- Every error carries a `type` string and a numeric `code`, and
--- `box.error.new({type = ..., code = ..., message = ...})` keeps both
--- across IPROTO, so the same kind tables serve the in-process surface
--- and the wire procedures. Both halves are dlm's own rather than the
--- core's: the `type` is the Lua kind name with the `DLM_` prefix, and
--- the `code` is a base that spells `DLM` in ASCII plus the kind's
--- ordinal, a number outside the range the core's error registry has
--- reached. Whatever the core itself decides keeps the core's own pair,
--- so a reader holding only a number -- a log line, a metric label, a
--- connector with no dlm table -- never mistakes one for the other.
---
--- The base never moves and ordinals are append-only: a code that has
--- reached a log line or a metric label is a contract. Classify by
--- `type`; errors.is matches the whole pair, so a core error under a
--- core class name and a foreign error that copied one half of a dlm
--- pair are both refused. Messages are for humans and may change.
local metrics = require('dlm.metrics')

local errors = {}

-- The base spells 'DLM' in ASCII, so a published code names its owner. The `code` the
-- wire carries is a uint32 that wraps at 2^32, which is why the
-- ordinals stay a small range above the base.
local CODE_BASE = 0x444C4D

-- One ordinal per kind, assigned once and never renumbered: the two halves
-- follow from the name and the ordinal, so a kind added here is namespaced
-- by construction.
local ORDINALS = {
    ILLEGAL_PARAMS = 1,
    IN_USE = 2,
    NOT_FOUND = 3,
    STALE_TOKEN = 4,
    NOT_INITIALIZED = 5,
    READ_ONLY = 6,
}

-- A kind table is the only place its pair is published.
for kind, ordinal in pairs(ORDINALS) do
    errors[kind] = {type = 'DLM_' .. kind, code = CODE_BASE + ordinal}
end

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
    -- The box.error objects are cdata carrying `type` and `code`; a Lua
    -- table error may carry the same fields. Strings, numbers and
    -- booleans are refused without being indexed.
    if type(err) ~= 'cdata' and type(err) ~= 'table' then
        return false
    end
    return err.type == kind.type and err.code == kind.code
end

return errors
