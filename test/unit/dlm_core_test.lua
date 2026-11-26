--- Unit tests for the pure-Lua parts of dlm/core.lua: the argument
--- validators, token generation, and the caller-token contract. The
--- validators raise before touching storage, so these run without any
--- box; the transaction bodies are covered by the integration suite.
local t = require('luatest')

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

-- test_acquire_token_and_arity_validation checks the optional token
-- bound and that three arguments are the ceiling.
function g.test_acquire_token_and_arity_validation()
    assert_illegal(core.validate_acquire, 'k', 30, 7)             -- A number instead of a token.
    assert_illegal(core.validate_acquire, 'k', 30, '')            -- Empty token.
    assert_illegal(core.validate_acquire, 'k', 30, string.rep('t', 256))
    assert_illegal(core.validate_acquire, 'k', 30, 'T', 'extra')  -- Arity above three.

    core.validate_acquire('k', 30, nil)                           -- Three args, accepted.
    core.validate_acquire('k', 30, string.rep('t', 255))          -- Boundary, accepted.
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
