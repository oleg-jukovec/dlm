--- The dlm service logic: schema management, acquire and release.
--
-- Every mutation runs in one transaction with read-confirmed isolation
-- and the sync flag, so lock state survives an RW failover. A single RW
-- instance of the storage group serializes writes per lock name, and
-- token fencing is an exact-string comparison against the row.

local fiber = require('fiber')
local uuid = require('uuid')

local errors = require('dlm.errors')

local core = {}

local SPACE_NAME = 'dlm_locks'

-- Tuple field numbers.
local NAME = 1
local TOKEN = 2
local EXPIRES_AT = 3
local ACQUIRED_AT = 4

-- Hard-coded bounds, deliberately not configurable.
local MAX_NAME_LEN = 255  -- Bytes.
local MAX_TOKEN_LEN = 255 -- Bytes.
local MIN_TTL = 1         -- Seconds, the lower bound of the ttl.
local MIN_TIMEOUT = 0     -- Seconds, the lower bound of the timeout; 0 is one attempt.
local POLL_INTERVAL = 0.1 -- Seconds, the longest a waiting caller sleeps between attempts.

local TUPLE_FORMAT = {
    {name = 'name', type = 'string'},
    {name = 'token', type = 'string'},
    {name = 'expires_at', type = 'number'},
    {name = 'acquired_at', type = 'number'},
}

local function is_integer(value)
    -- type() already excludes cdata and everything non-numeric. `% 1
    -- == 0` is exactly the whole numbers: 30.5 fails, NaN and Inf
    -- produce NaN and fail. This form survives the LuaJIT JIT (where
    -- ffi casts always report number for numbers) and needs no
    -- math.type, which this build lacks.
    return type(value) == 'number' and value % 1 == 0
end

local function is_string(value, max_len)
    return type(value) == 'string' and #value >= 1 and #value <= max_len
end

-- A wire NULL arrives as box.NULL: a cdata that keeps its key yet
-- compares equal to nil, so the options argument and every option value
-- is tested by type() -- `~= nil` would pass a wire NULL for absence.
local function validate_opts(opts)
    if type(opts) ~= 'table' then
        errors.new(errors.ILLEGAL_PARAMS,
                   'dlm.acquire options must be a table of token and timeout')
    end
    for key, value in pairs(opts) do
        if key == 'token' then
            if not is_string(value, MAX_TOKEN_LEN) then
                errors.new(errors.ILLEGAL_PARAMS,
                           ('options key token must be a string of ' ..
                            '1..%d bytes'):format(MAX_TOKEN_LEN))
            end
        elseif key == 'timeout' then
            if not is_integer(value) or value < MIN_TIMEOUT then
                errors.new(errors.ILLEGAL_PARAMS,
                           ('options key timeout must be an integer of at ' ..
                            'least %d seconds'):format(MIN_TIMEOUT))
            end
        else
            errors.new(errors.ILLEGAL_PARAMS,
                       ('dlm.acquire options accept token and timeout, got %s')
                       :format(tostring(key)))
        end
    end
end

-- validate_acquire checks one CALL's arguments before any storage
-- access: name is a string of 1..MAX_NAME_LEN bytes, ttl is an integer
-- of at least MIN_TTL seconds with no upper bound, and the optional
-- third argument is an options map validate_opts accepts. There are
-- exactly 2 or 3 arguments; an omitted options argument and an explicit
-- Lua nil both become the empty map.
--
-- The wire CALL hands the argument array to the `function(...)` body,
-- so the argument count survives to here: nils inside the array are
-- explicit arguments, and only trailing excess is what `select('#')`
-- reports beyond the parameters.
function core.validate_acquire(...)
    local argc = select('#', ...)
    if argc < 2 or argc > 3 then
        errors.new(errors.ILLEGAL_PARAMS,
                   'dlm.acquire takes 2 or 3 arguments: name, ttl, opts')
    end
    local name, ttl, opts = ...
    if not is_string(name, MAX_NAME_LEN) then
        errors.new(errors.ILLEGAL_PARAMS,
                   ('name must be a string of 1..%d bytes'):format(MAX_NAME_LEN))
    end
    if not is_integer(ttl) or ttl < MIN_TTL then
        errors.new(errors.ILLEGAL_PARAMS,
                   ('ttl must be an integer of at least %d seconds')
                   :format(MIN_TTL))
    end
    if type(opts) == 'nil' then
        opts = {}
    else
        validate_opts(opts)
    end
    return name, ttl, opts
end

-- validate_release is the same discipline: exactly 2 arguments, a
-- bounded name, token nil or a bounded string. A nil token passing
-- validation is deliberate: it then fails the exact-match fencing
-- with STALE_TOKEN instead of masquerading as a parameter error.
function core.validate_release(...)
    local argc = select('#', ...)
    if argc ~= 2 then
        errors.new(errors.ILLEGAL_PARAMS,
                   'dlm.release takes exactly 2 arguments: name, token')
    end
    local name, token = ...
    if not is_string(name, MAX_NAME_LEN) then
        errors.new(errors.ILLEGAL_PARAMS,
                   ('name must be a string of 1..%d bytes'):format(MAX_NAME_LEN))
    end
    if token ~= nil and not is_string(token, MAX_TOKEN_LEN) then
        errors.new(errors.ILLEGAL_PARAMS,
                   ('token must be nil or a string of 1..%d bytes')
                   :format(MAX_TOKEN_LEN))
    end
end

-- mint_token generates a uuid string; it is the only token shape the
-- service ever invents.
function core.mint_token()
    return uuid.str(uuid.new())
end

-- effective_token is the caller-supplied-token contract: a passed
-- token is adopted verbatim, nil means mint one.
function core.effective_token(token)
    if token ~= nil then
        return token
    end
    return core.mint_token()
end

local function space_or_raise()
    -- A missing space is the window left by free(): the stored
    -- procedures outlive it and must answer with a typed error, not a
    -- raw Lua error through IPROTO.
    local space = box.space[SPACE_NAME]
    if space == nil then
        errors.new(errors.NOT_INITIALIZED,
                   ('space %q is missing: dlm.init() must run on the RW ' ..
                    'instance of the storage group'):format(SPACE_NAME))
    end
    return space
end

local function assert_writable(what)
    -- box.info.ro, not box.cfg.read_only: the former is true on a
    -- follower while the latter is not.
    if box.info.ro then
        errors.new(errors.READ_ONLY,
                   ('dlm.%s() must run on the RW instance of the storage ' ..
                    'group'):format(what))
    end
end

-- box.begin() takes the isolation level as the enum value; the
-- string name is not accepted. The enum table is missing from the
-- luacheck tarantool std, hence the scoped ignore.
-- luacheck: push ignore 143
local READ_CONFIRMED = box.txn_isolation_level.READ_CONFIRMED
-- luacheck: pop

-- Every mutation is exactly one transaction: read-confirmed isolation
-- plus the sync flag. Nothing else runs inside, and the body never
-- yields between the read and the write.
local function transact(mutation)
    box.begin({
        txn_isolation = READ_CONFIRMED,
        is_sync = true,
    })
    -- The mutation returns a table or nil, or raises; {pcall(...)}
    -- carries the single result through without table.pack.
    local result = {pcall(mutation)}
    if not result[1] then
        box.rollback()
        -- Re-raise the very error object, whatever it is: typed errors
        -- keep their type and code, core errors (MVCC conflict,
        -- sync-queue failures) pass through untouched.
        error(result[2], 0)
    end
    -- Box.commit() may itself raise: MVCC conflict, sync-queue error.
    box.commit()
    return result[2]
end

-- init creates the one space lock state lives in. It registers
-- nothing: the stored procedures are the role's business. Idempotent
-- and cheap, so a config reload may run it again.
function core.init()
    assert_writable('init')
    local space = box.schema.space.create(SPACE_NAME, {
        if_not_exists = true,
        is_sync = true, -- Lock state must survive an RW failover.
        format = TUPLE_FORMAT,
    })
    space:create_index('primary', {
        if_not_exists = true,
        parts = {{field = NAME, type = 'string'}},
    })
end

-- free drops the space but never the stored procedures; idempotent.
-- The gap until the next init() is a legitimate state: the surface
-- stays callable and reports NOT_INITIALIZED.
function core.free()
    assert_writable('free')
    local space = box.space[SPACE_NAME]
    if space ~= nil then
        space:drop()
    end
end

-- wake_at is the instant the next acquire attempt should run: the
-- earliest of the next poll tick, the caller's own deadline and the
-- expiry of the row the previous attempt lost to.
function core.wake_at(now, deadline, expires_at)
    return math.min(now + POLL_INTERVAL, deadline, expires_at)
end

-- in_use reports that a foreign party holds the lock; a caller that
-- asked to wait gets the patience that ran out in the message.
local function in_use(name, waited)
    if waited == 0 then
        errors.new(errors.IN_USE, ('lock %q is held'):format(name))
    end
    errors.new(errors.IN_USE,
               ('lock %q is held, %s s of waiting did not free it')
               :format(name, waited))
end

-- attempt runs the grant/refresh/conflict decision in one transaction;
-- an attempt that loses hands back the expiry of the row it lost to.
local function attempt(space, name, ttl, token)
    return transact(function()
        local row = space:get({name})
        local now = fiber.clock()
        if row == nil or row[EXPIRES_AT] <= now then
            -- Nobody holds it: absent, or present but dead. An
            -- expired row is inert, its token is not honoured, and it
            -- is replaced whole.
            local effective = core.effective_token(token)
            space:put({name, effective, now + ttl, now})
            return {token = effective}
        end
        if row[TOKEN] == token then
            -- Refresh: the lease extends, acquired_at and the token
            -- stay.
            space:put({name, row[TOKEN], now + ttl, row[ACQUIRED_AT]})
            return {token = row[TOKEN]}
        end
        -- A presented nil never matches the stored token, so it
        -- conflicts like any foreign token.
        return {held_until = row[EXPIRES_AT]}
    end)
end

-- acquire takes the lock or reports why not. It returns
-- {token = <effective token>}.
--
-- Re-sending (name, ttl, {token = <current token>}) refreshes the lease
-- in place: it never mints a second token and never fails as a
-- conflict. `opts.timeout` bounds how long a conflicting call repeats
-- its decision in its own CALL fiber, one request in flight and the
-- service keeping no waiter state, before it reports IN_USE; an absent
-- timeout and 0 make exactly one attempt.
function core.acquire(...)
    local name, ttl, opts = core.validate_acquire(...)
    local space = space_or_raise()
    local token = opts.token
    local timeout = opts.timeout or 0
    local deadline = fiber.clock() + timeout
    while true do
        local outcome = attempt(space, name, ttl, token)
        if outcome.held_until == nil then
            return outcome
        end
        local now = fiber.clock()
        if now >= deadline then
            in_use(name, timeout)
        end
        local wake_at = core.wake_at(now, deadline, outcome.held_until)
        if wake_at > now then
            fiber.sleep(wake_at - now)
        end
    end
end

-- release deletes the row on an exact token match and returns nil;
-- every other outcome raises.
function core.release(...)
    core.validate_release(...)
    local name, token = ...
    local space = space_or_raise()
    return transact(function()
        local row = space:get({name})
        if row == nil then
            return errors.new(errors.NOT_FOUND,
                              ('lock %q does not exist'):format(name))
        end
        if row[EXPIRES_AT] <= fiber.clock() then
            -- The expiry check comes before the token check: a dead
            -- lock is NOT_FOUND whoever the presented token claims to
            -- be, and the corpse is left for whoever re-acquires it.
            return errors.new(errors.NOT_FOUND,
                              ('lock %q has expired'):format(name))
        end
        if row[TOKEN] ~= token then
            return errors.new(errors.STALE_TOKEN,
                              ('token does not fence lock %q'):format(name))
        end
        space:delete({name})
        return nil
    end)
end

return core
