--- Unit tests for the pure-Lua parts of dlm/core.lua: the argument
--- validators, the wake-up decision of a waiting acquire, token
--- generation, and the caller-token contract. The validators raise
--- before touching storage, so these run without any box; the
--- transaction bodies are covered by the integration suite.
local t = require('luatest')
local msgpack = require('msgpack')

local core = require('dlm.core')
local errors = require('dlm.errors')

local g = t.group('dlm_core')

-- Every rejection must raise exactly this kind.
local function assert_illegal(fn, ...)
    local ok, err = pcall(fn, ...)
    t.assert(not ok, 'the call must raise')
    t.assert(errors.is(err, errors.ILLEGAL_PARAMS),
             ('rejection must be typed ILLEGAL_PARAMS, got %s/%s')
             :format(tostring(err.type), tostring(err.code)))
end

-- test_acquire_name_validation checks that the name must be a string
-- of 1..255 bytes and that arity below two is rejected.
function g.test_acquire_name_validation()
    assert_illegal(core.validate_acquire)                     -- No args at all.
    assert_illegal(core.validate_acquire, 'only_one_arg')     -- Arity below two.
    assert_illegal(core.validate_acquire, nil, 30)            -- Name missing.
    assert_illegal(core.validate_acquire, 42, 30)             -- A number instead of a name.
    assert_illegal(core.validate_acquire, true, 30)           -- A boolean instead of a name.
    assert_illegal(core.validate_acquire, '', 30)             -- Empty name.
    assert_illegal(core.validate_acquire, string.rep('n', 256), 30)

    core.validate_acquire(string.rep('n', 255), 30)           -- Boundary, accepted.
    core.validate_acquire('k', 30)
end

-- test_acquire_ttl_validation checks that the ttl is required and
-- must be a whole number of seconds at or above one, with no upper
-- bound and never a silent clamp.
function g.test_acquire_ttl_validation()
    assert_illegal(core.validate_acquire, 'k')                -- TTL missing.
    assert_illegal(core.validate_acquire, 'k', nil)           -- An explicit nil TTL.
    assert_illegal(core.validate_acquire, 'k', 0)
    assert_illegal(core.validate_acquire, 'k', -1)
    assert_illegal(core.validate_acquire, 'k', 30.5)          -- A fractional TTL.
    assert_illegal(core.validate_acquire, 'k', '30')          -- A string TTL.
    assert_illegal(core.validate_acquire, 'k', true)          -- A boolean TTL.
    assert_illegal(core.validate_acquire, 'k', 0 / 0)         -- A NaN TTL.
    assert_illegal(core.validate_acquire, 'k', 1 / 0)         -- An infinite TTL.

    core.validate_acquire('k', 1)
    core.validate_acquire('k', 3600)
    core.validate_acquire('k', 24 * 3600)
    core.validate_acquire('k', 2 ^ 40)                        -- Large ttls are accepted, never clamped.
end

-- test_acquire_accepts_the_options_forms checks that every documented
-- options shape validates and the absent forms normalize to an empty map.
function g.test_acquire_accepts_the_options_forms()
    local omitted = select(3, core.validate_acquire('k', 30))
    local explicit_nil = select(3, core.validate_acquire('k', 30, nil))

    for _, opts in ipairs({{}, {token = 'T1'}, {timeout = 0}, {timeout = 30},
                           {token = 'T1', timeout = 30},
                           {token = string.rep('t', 255)}, -- Length boundary.
                           {timeout = 2 ^ 40}}) do          -- No upper bound, no clamp.
        local name, ttl, options = core.validate_acquire('k', 30, opts)
        t.assert_equals(name, 'k')
        t.assert_equals(ttl, 30)
        t.assert_type(options, 'table')
    end

    for _, opts in ipairs({omitted, explicit_nil}) do
        t.assert_type(opts, 'table')
        t.assert_equals(next(opts), nil, 'the absent forms normalize to an empty map')
    end
end

-- test_acquire_rejects_options_that_are_not_a_table checks that a third
-- argument which is not a table is refused, the old positional token and
-- a wire NULL included.
function g.test_acquire_rejects_options_that_are_not_a_table()
    assert_illegal(core.validate_acquire, 'k', 30, 'T1')               -- The old positional token.
    assert_illegal(core.validate_acquire, 'k', 30, string.rep('t', 256))
    assert_illegal(core.validate_acquire, 'k', 30, '')
    assert_illegal(core.validate_acquire, 'k', 30, 7)
    assert_illegal(core.validate_acquire, 'k', 30, true)
    assert_illegal(core.validate_acquire, 'k', 30, print)              -- A function is not a map.
    assert_illegal(core.validate_acquire, 'k', 30, msgpack.NULL)       -- A NULL is not absence.
end

-- test_acquire_rejects_keys_that_are_not_token_or_timeout checks that an
-- unknown option key is refused, so a typo cannot mean "no waiting".
function g.test_acquire_rejects_keys_that_are_not_token_or_timeout()
    assert_illegal(core.validate_acquire, 'k', 30, {tiemout = 5})      -- The typo case.
    assert_illegal(core.validate_acquire, 'k', 30, {foo = 1})
    assert_illegal(core.validate_acquire, 'k', 30, {Token = 'T1'})     -- Case matters.
    assert_illegal(core.validate_acquire, 'k', 30, {'token'})          -- Array part.
    assert_illegal(core.validate_acquire, 'k', 30, {[2] = 5})          -- Numeric key.
    assert_illegal(core.validate_acquire, 'k', 30, {[true] = 5})       -- Any non-string key.
end

-- test_acquire_rejects_option_values_that_are_out_of_contract checks the
-- token bound and that a timeout is a whole number of non-negative seconds.
function g.test_acquire_rejects_option_values_that_are_out_of_contract()
    assert_illegal(core.validate_acquire, 'k', 30, {token = 5})
    assert_illegal(core.validate_acquire, 'k', 30, {token = ''})
    assert_illegal(core.validate_acquire, 'k', 30, {token = string.rep('t', 256)})
    assert_illegal(core.validate_acquire, 'k', 30, {token = true})
    assert_illegal(core.validate_acquire, 'k', 30, {token = {}})
    assert_illegal(core.validate_acquire, 'k', 30, {timeout = -1})
    assert_illegal(core.validate_acquire, 'k', 30, {timeout = 0.5})
    assert_illegal(core.validate_acquire, 'k', 30, {timeout = '30'})
    assert_illegal(core.validate_acquire, 'k', 30, {timeout = true})
    assert_illegal(core.validate_acquire, 'k', 30, {timeout = 0 / 0})
    assert_illegal(core.validate_acquire, 'k', 30, {timeout = 1 / 0})
    assert_illegal(core.validate_acquire, 'k', 30, {timeout = -1 / 0})
end

-- test_acquire_rejects_a_null_option_value covers the one value that
-- cannot be caught by comparing with nil: a decoded msgpack NULL keeps
-- its key and compares equal to nil, so option values are read by type.
function g.test_acquire_rejects_a_null_option_value()
    local decoded = msgpack.decode(msgpack.encode({token = msgpack.NULL}))
    t.assert_equals(type(decoded.token), 'cdata')
    t.assert(decoded.token == nil, 'a decoded NULL compares equal to nil')
    assert_illegal(core.validate_acquire, 'k', 30, decoded)

    local opts = {timeout = msgpack.NULL}
    t.assert(opts.timeout == nil, 'a NULL keeps its key but compares equal to nil')
    t.assert_equals(type(next(opts)), 'string', 'the key is really there')
    assert_illegal(core.validate_acquire, 'k', 30, opts)
end

-- test_acquire_arity_validation checks that a fourth argument is refused
-- even behind a legal options map.
function g.test_acquire_arity_validation()
    assert_illegal(core.validate_acquire)
    assert_illegal(core.validate_acquire, 'k')
    assert_illegal(core.validate_acquire, 'k', 30, {token = 'T1'}, 'extra')

    core.validate_acquire('k', 30, {token = 'T1'})
end

-- test_wake_at_picks_the_earliest_event checks that a waiting acquire
-- wakes at the earliest of the poll tick, its own deadline and the expiry
-- of the row it lost to.
function g.test_wake_at_picks_the_earliest_event()
    t.assert_equals(core.wake_at(10, 20, 19.5), 10.1)    -- The poll tick comes first.
    t.assert_equals(core.wake_at(10, 20, 10.04), 10.04)  -- The lease dies first.
    t.assert_equals(core.wake_at(10, 20, 10.1), 10.1)    -- Tick and expiry agree.
    t.assert_equals(core.wake_at(10, 10.05, 19), 10.05)  -- The patience ends first.
    t.assert_equals(core.wake_at(10, 20, 9.5), 9.5)      -- Nothing to wait for.

    for _, expires_at in ipairs({5, 10.04, 10.1, 19.5, 2 ^ 40}) do
        local wake_at = core.wake_at(10, 10.05, expires_at)
        t.assert_type(wake_at, 'number')
        t.assert(wake_at <= 10.05,
                 ('the deadline bounds the wake-up, got %s'):format(wake_at))
    end
end

-- test_release_validation checks the exact two-argument arity and the
-- token bound. A nil token is legal here on purpose: fencing rejects
-- it later as STALE_TOKEN, it is not a parameter error.
function g.test_release_validation()
    assert_illegal(core.validate_release)
    assert_illegal(core.validate_release, 'k')                    -- Arity below two.
    assert_illegal(core.validate_release, 'k', 'T', 'extra')      -- Arity above two.
    assert_illegal(core.validate_release, nil, 'T')
    assert_illegal(core.validate_release, 42, 'T')
    assert_illegal(core.validate_release, '', 'T')
    assert_illegal(core.validate_release, string.rep('n', 256), 'T')
    assert_illegal(core.validate_release, 'k', 7)
    assert_illegal(core.validate_release, 'k', string.rep('t', 256))

    core.validate_release('k', 'T')
    core.validate_release('k', nil)
end

-- test_minted_token_is_a_uuid_string checks the 36-byte 8-4-4-4-12
-- shape: uuid.new() hands back cdata and mint_token must flatten it
-- to the string form. Four dashes, exactly, at 9, 14, 19 and 24.
function g.test_minted_token_is_a_uuid_string()
    local token = core.mint_token()
    t.assert_type(token, 'string')
    t.assert_equals(#token, 36)
    local groups = {token:match('^([%x]+)-([%x]+)-([%x]+)-([%x]+)-([%x]+)$')}
    t.assert_equals(#groups, 5, 'must look like 8-4-4-4-12 hex groups')
    local dashes, dash_count = token:gsub('-', '')
    t.assert_equals(dash_count, 4)
    t.assert_equals(#dashes, 36 - 4)
    t.assert(token:sub(9, 9) == '-')
    t.assert(token:sub(14, 14) == '-')
    t.assert(token:sub(19, 19) == '-')
    t.assert(token:sub(24, 24) == '-')
end

-- test_minted_tokens_never_repeat is the collision sanity check.
function g.test_minted_tokens_never_repeat()
    local seen = {}
    for _ = 1, 1000 do
        local token = core.mint_token()
        t.assert(seen[token] == nil, 'duplicate generated token: ' .. token)
        seen[token] = true
    end
end

-- test_effective_token_contract checks that a supplied token is
-- adopted verbatim -- the service never rewrites or normalizes it --
-- and that nil means "generate one". Empty-string acceptance is the
-- validator's business, not this function's.
function g.test_effective_token_contract()
    local supplied = string.rep('t', 255)
    t.assert_equals(core.effective_token(supplied), supplied)
    t.assert_equals(core.effective_token(''), '')
    t.assert_not_equals(core.effective_token(nil), nil)
    t.assert_equals(#core.effective_token(nil), 36)
end
