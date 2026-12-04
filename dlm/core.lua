--- The dlm service logic: schema management, acquire and release.
--
-- Every mutation runs in one transaction whose two options carry
-- separate guarantees: the sync flag is what lets lock state survive an
-- RW failover, read-confirmed is what makes each decision read state
-- whose commit has finished, and both need the MVCC engine (transact
-- says why). A single RW instance of the storage group serializes
-- writes per lock name, and token fencing is an exact-string comparison
-- against the row.

local fiber = require('fiber')
local uuid = require('uuid')

local errors = require('dlm.errors')
local metrics = require('dlm.metrics')

local core = {}

local SPACE_NAME = 'dlm_locks'
local EXPIRY_INDEX = 'expires_at_idx'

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
    -- The type() call already excludes cdata and everything non-numeric. `% 1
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
    -- Use box.info.ro, not box.cfg.read_only: the former is true on a
    -- follower while the latter is not.
    if box.info.ro then
        errors.new(errors.READ_ONLY,
                   ('dlm.%s() must run on the RW instance of the storage ' ..
                    'group'):format(what))
    end
end

-- The box.begin() call takes the isolation level as the enum value; the
-- string name is not accepted. The enum table is missing from the
-- luacheck tarantool std, hence the scoped ignore.
-- luacheck: push ignore 143
local READ_CONFIRMED = box.txn_isolation_level.READ_CONFIRMED
-- luacheck: pop

-- transact runs one mutation as exactly one transaction. It decides
-- nothing about what a raised error means: it hands the very object
-- back, and the caller classifies it.
local function transact(mutation)
    -- The options are an invariant of the service, not a tuning knob.
    -- read-confirmed makes visible only transactions that finished
    -- commit, and every dlm write is synchronous, so a lock answer
    -- never rests on a grant or a delete a lost quorum or an RW failover
    -- can still roll back; read-committed would read a commit that has
    -- started and not finished.
    --
    -- The MVCC engine is what puts that boundary between written and
    -- confirmed, and it is the only thing that notices two transactions
    -- deciding on one lock row, so an instance running this code needs
    -- use_mvcc_engine. Without the engine this option is inert and every
    -- other fiber reads writes still in flight: an acquire answers IN_USE
    -- about a row that never comes into existence, or takes a name over
    -- a delete that never confirms. Without it every such writer commits
    -- and the last write wins, so the conflict abort is_conflict
    -- classifies never happens and the re-run it owes a caller is dead
    -- code; and a body that ever yields after a write dies with a core
    -- error no dlm error kind names.
    --
    -- Surviving an RW failover is the sync flag's job, not the
    -- isolation level's. The body yields nothing today, and that is not
    -- what makes a decision safe: the engine can suspend this fiber
    -- inside its own critical section while another transaction holds
    -- the row, after the read that decided the answer was already
    -- taken.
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
    -- The box.commit() call may itself raise: MVCC conflict, sync-queue error.
    box.commit()
    return result[2]
end

local TRANSACTION_CONFLICT = box.error.TRANSACTION_CONFLICT

-- is_conflict tells a conflict abort apart from every other error the
-- core can hand back. A conflict is a lost attempt rather than an
-- answer: the aborted transaction's read view predates the write that
-- invalidated it, so re-reading and re-deciding against the newer
-- committed state is what the service owes the caller. Token fencing
-- makes a re-run safe: whatever the fresh read decides is what the
-- caller gets, and an expired corpse stays inert as always.
--
-- The abort reaches Lua as a box error object, whose type() reports
-- cdata rather than table, so the code is what identifies it either
-- way -- unlike dlm's own kinds, which are tables counted in a scheme of
-- their own. A value that cannot carry a code is refused without being
-- indexed. The sync-queue failure class is not a conflict and stays the
-- caller's to see.
local function is_conflict(err)
    if type(err) ~= 'cdata' and type(err) ~= 'table' then
        return false
    end
    return err.code == TRANSACTION_CONFLICT
end

-- one_shot_write runs a mutation that spends no patience. Its
-- conflict-aborted attempt gets exactly one re-run; a second identical
-- abort reaches the caller as the core error it is, because inventing
-- an outcome for a write that waited on nothing is worse than
-- reporting what the engine said.
local function one_shot_write(mutation)
    local ok, outcome = pcall(transact, mutation)
    if ok then
        return outcome
    end
    if not is_conflict(outcome) then
        error(outcome, 0)
    end
    ok, outcome = pcall(transact, mutation)
    if not ok then
        error(outcome, 0)
    end
    return outcome
end

-- init creates the one space lock state lives in. It registers
-- nothing: the stored procedures are the role's business. Idempotent
-- and cheap, so a config reload may run it again. The expiry index is
-- part of the schema, not of a GC configuration: dlm owns the space,
-- so only dlm can guarantee the index a bounded collection pass names
-- exists on every instance of the group, and it is non-unique because
-- any number of leases may die at one instant.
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
    space:create_index(EXPIRY_INDEX, {
        if_not_exists = true,
        unique = false,
        parts = {{field = EXPIRES_AT, type = 'number'}},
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
-- an attempt that loses hands back the expiry of the row it lost to. A
-- win hands back the token and `taken`: whether the row was absent or
-- inert (a grant) or held by the caller's own token (a refresh).
local function attempt(space, name, ttl, token)
    return transact(function()
        local row = space:get({name})
        local now = fiber.time()
        if row == nil or row[EXPIRES_AT] <= now then
            -- Nobody holds it: absent, or present but dead. An
            -- expired row is inert, its token is not honoured, and it
            -- is replaced whole.
            local effective = core.effective_token(token)
            space:put({name, effective, now + ttl, now})
            return {token = effective, taken = true}
        end
        if row[TOKEN] == token then
            -- Refresh: the lease extends, acquired_at and the token
            -- stay.
            space:put({name, row[TOKEN], now + ttl, row[ACQUIRED_AT]})
            return {token = row[TOKEN], taken = false}
        end
        -- A presented nil never matches the stored token, so it
        -- conflicts like any foreign token.
        return {held_until = row[EXPIRES_AT]}
    end)
end

-- acquire_attempt classifies how one attempt of the patience loop
-- ended: the grant table, or the expiry of the row the attempt lost to,
-- or nil plus the conflict abort it lost to. A conflict hands back no
-- expiry: an aborted read view says nothing about who holds the lock
-- now, so the caller that asked to wait wakes on the next poll tick.
local function acquire_attempt(space, name, ttl, token)
    local ok, outcome = pcall(attempt, space, name, ttl, token)
    if ok then
        return outcome
    end
    if not is_conflict(outcome) then
        error(outcome, 0)
    end
    return nil, outcome
end

-- acquire takes the lock or reports why not. It returns
-- {token = <effective token>}.
--
-- Re-sending (name, ttl, {token = <current token>}) refreshes the lease
-- in place: it never mints a second token and never fails as a
-- conflict. `opts.timeout` bounds how long a conflicting call repeats
-- its decision in its own CALL fiber, one request in flight and the
-- service keeping no waiter state, before it reports IN_USE; an absent
-- timeout and 0 make a single decision, save the one re-run that
-- decision is owed when its transaction aborts on a conflict. A
-- conflict abort never reaches a caller that asked to wait, and a
-- caller without patience reports IN_USE unless the re-run aborted
-- identically, which is the core's own error to hand back.
function core.acquire(...)
    local name, ttl, opts = core.validate_acquire(...)
    local space = space_or_raise()
    local token = opts.token
    local timeout = opts.timeout or 0
    local deadline = fiber.time() + timeout
    -- A caller without patience is a one-shot write and gets the
    -- one_shot_write rule: one re-run of a conflict-aborted attempt, a
    -- second identical abort reported. A caller that asked to wait
    -- spends its patience instead, and a conflict abort never reaches
    -- it: patience exhaustion answers IN_USE however the last attempt
    -- ended.
    local one_shot = timeout == 0
    local aborted_run = 0
    while true do
        local outcome, abort = acquire_attempt(space, name, ttl, token)
        if outcome == nil then
            aborted_run = aborted_run + 1
        else
            aborted_run = 0
            if outcome.held_until == nil then
                -- One outcome per operation: a waiting acquire bumps
                -- once, at the win, and an internal re-run bumps
                -- nothing extra.
                if outcome.taken then
                    metrics.granted()
                else
                    metrics.refreshed()
                end
                return {token = outcome.token}
            end
        end
        local now = fiber.time()
        local wake_at
        if now < deadline then
            -- A caller that asked to wait tries again at the earliest of
            -- the next poll tick, its own deadline and the expiry of the
            -- row it lost to.
            wake_at = core.wake_at(now, deadline,
                                   outcome ~= nil and outcome.held_until or math.huge)
        elseif not one_shot or aborted_run == 0 then
            -- Patience is over: the caller reports the conflict it
            -- waited through, and a caller that asked to wait never
            -- hands a conflict abort to its own CALLer.
            in_use(name, timeout)
        elseif aborted_run > 1 then
            -- The one re-run a write without patience is owed has
            -- already run and aborted identically, and no patience was
            -- asked for to spend on a third: the core error is the
            -- honest answer rather than an outcome the service invents.
            error(abort, 0)
        else
            -- The owed re-run waits a whole poll tick on purpose. The
            -- transaction that invalidated the aborted attempt may still
            -- be in flight, and re-running straight into it is a second
            -- loss at the same instant, which is what the wake rule is
            -- there to avoid.
            wake_at = now + POLL_INTERVAL
        end
        if wake_at ~= nil and wake_at > now then
            fiber.sleep(wake_at - now)
        end
    end
end

-- release deletes the row on an exact token match and returns nil;
-- every other outcome raises, so a normal return is the one signal
-- that a live row was deleted here.
function core.release(...)
    core.validate_release(...)
    local name, token = ...
    local space = space_or_raise()
    local outcome = one_shot_write(function()
        local row = space:get({name})
        if row == nil then
            return errors.new(errors.NOT_FOUND,
                              ('lock %q does not exist'):format(name))
        end
        if row[EXPIRES_AT] <= fiber.time() then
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
    metrics.released()
    return outcome
end

-- iterate_expired is the cutter an expirationd task names in its
-- iterate_with option: it hands back a pass over the space the task
-- points at, in expiry order, cut at the first row whose lease was
-- still alive when the pass began. The cut bounds the reads as well as
-- the work: a lease beyond it is never fetched, so no verdict and no
-- delete can reach it, and extending a lease moves it beyond the cut
-- rather than under it.
--
-- The wrapper counts each row once at its hand-over. A chained
-- iterator is a triple, not a function, so the wrapper must pass the
-- state and control a consumer hands back through to the generator
-- behind it, or the pass dies in the consumer's hands.
function core.iterate_expired(subject)
    local name = type(subject) == 'table' and subject.space or subject
    local space = box.space[name]
    local cutoff = fiber.time()
    local pass, state, control = space.index[EXPIRY_INDEX]:pairs(nil, {iterator = 'ALL'})
        :take_while(function(tuple)
            return tuple[EXPIRES_AT] < cutoff
        end)
    return function(...)
        local next_state, tuple = pass(...)
        if tuple ~= nil then
            metrics.expired(1)
        end
        return next_state, tuple
    end, state, control
end

-- collect_expired is the hook an expirationd task names in its
-- process_expired_tuple option: it is handed a row the task's own
-- predicate already judged collectable, and it collects the row only
-- if a fresh read inside the deleting transaction still judges it so.
-- A predicate that yields between reading a row and judging its fate
-- carries that verdict over a window in which a holder can refresh
-- the lease; the verdict is stale the moment the window closes, and
-- only the fresh read inside this transaction is the one that counts.
--
-- The read, the decision and the delete share one transaction with no
-- yield between them, so the only writer that can still slip in is one
-- whose transaction started before this read and has not finished
-- committing; MVCC answers that with a conflict abort, which this
-- entry contains rather than re-raising: the row survives the pass and
-- the next pass decides again from state as new as itself. Nothing
-- escapes to the task as an error, so no conflicting batch can end its
-- worker fiber and the task's cycle is never interrupted.
--
-- Under atomic_iteration the pass holds one transaction open across
-- the whole batch, and this hook's own transaction would be a nested
-- begin, which the core refuses: the pairing leaves atomic_iteration
-- unset, the way the documented block has it.
--
-- The second argument is the task's own args, which configure its
-- predicate: this entry decides from dlm's expiry field alone, hence
-- the unused argument, hence the scoped ignore.
-- luacheck: push ignore 212
function core.collect_expired(space, args, tuple)
    -- The hand-over is checked before any storage access, the way every
    -- published entry answers a bad argument: the space the task points
    -- at is a name or an id, and the row it hands over carries a lock
    -- name. A pairing that hands over anything else is miswired, and
    -- DLM_ILLEGAL_PARAMS is the answer that names itself and lands in
    -- dlm_errors_total; an unchecked index would hand the task an
    -- anonymous core error instead.
    if type(space) ~= 'string' and not is_integer(space) then
        errors.new(errors.ILLEGAL_PARAMS,
                   'dlm.collect_expired space must be a space name or an id')
    end
    if (type(tuple) ~= 'table' and type(tuple) ~= 'cdata')
       or not is_string(tuple[NAME], MAX_NAME_LEN) then
        errors.new(errors.ILLEGAL_PARAMS,
                   ('dlm.collect_expired row must carry a name of 1..%d bytes')
                   :format(MAX_NAME_LEN))
    end
    space = box.space[space]
    local name = tuple[NAME]
    local ok, err = pcall(transact, function()
        local row = space:get({name})
        -- An absent row was collected or replaced already; a live one
        -- is a holder's refresh that won the window. Both simply wait
        -- for the next pass, which will read them anew.
        if row ~= nil and row[EXPIRES_AT] <= fiber.time() then
            space:delete({name})
        end
    end)
    -- A conflict is the race the hook exists to absorb. Every other
    -- failure -- a dropped space, a sync-queue refusal -- is the
    -- task's to hear, exactly as an unguarded delete would report it.
    if not ok and not is_conflict(err) then
        error(err, 0)
    end
end
-- luacheck: pop

return core
