--- Unit tests for the pure-Lua parts of dlm/core.lua: the argument
--- validators, the wake-up decision of a waiting acquire, token
--- generation, the caller-token contract, the wall clock the core
--- stamps and compares with, the cut a collection pass takes from the
--- expiry index, and what a transaction does when it aborts on a
--- conflict. The validators raise before touching storage, so they
--- run without any box; the fake-space pins run the transaction bodies,
--- the clock pins and the cut against a fake space and fake transaction
--- primitives, still without box.cfg. What a real engine does with them
--- is the integration suite's business.
local t = require('luatest')
local fiber = require('fiber')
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

local CONFLICT = box.error.TRANSACTION_CONFLICT
local SYNC_QUEUE_UNCLAIMED = box.error.SYNC_QUEUE_UNCLAIMED
-- The isolation enum is missing from the luacheck tarantool std, hence
-- the scoped ignore.
-- luacheck: push ignore 143
local READ_CONFIRMED = box.txn_isolation_level.READ_CONFIRMED
-- luacheck: pop

-- Tuple field numbers of the fake rows, the same layout as the real
-- space carries.
local NAME = 1
local TOKEN = 2
local EXPIRES_AT = 3
local ACQUIRED_AT = 4

-- txn_stub installs the fake lock space and the fake transaction
-- primitives one test drives, and hands the fixture back: rows holds the
-- committed tuples, begins, commits and rollbacks count what the core
-- ran, abort_on is the set of commits that answer an abort, abort_with
-- says which abort it is, rival is the tuple the competing transaction
-- committed - the write that made the aborted read view stale - and
-- always_abort answers every commit with an abort.
local function txn_stub(rows)
    local fixture = {
        rows = rows or {},
        staged = nil,
        open = false,
        begins = {},
        commits = 0,
        rollbacks = 0,
        abort_on = {},
        always_abort = false,
        rival = nil,
        abort_with = function()
            return box.error(CONFLICT)
        end,
    }

    function fixture.get(_, key)
        assert(fixture.open, 'a read must sit inside a transaction')
        return fixture.rows[key[NAME]]
    end

    function fixture.put(_, row)
        assert(fixture.open, 'a write must sit inside a transaction')
        fixture.staged = {op = 'put', row = row}
        return row
    end

    function fixture.delete(_, key)
        assert(fixture.open, 'a write must sit inside a transaction')
        fixture.staged = {op = 'delete', name = key[NAME]}
    end

    local primitives = {
        space = {dlm_locks = fixture},
        begin = function(options)
            fixture.begins[#fixture.begins + 1] = options
            fixture.open = true
            fixture.staged = nil
        end,
        commit = function()
            fixture.open = false
            fixture.commits = fixture.commits + 1
            if fixture.always_abort or fixture.abort_on[fixture.commits] then
                if fixture.rival ~= nil then
                    fixture.rows[fixture.rival[NAME]] = fixture.rival
                    fixture.rival = nil
                end
                error(fixture.abort_with())
            end
            if fixture.staged ~= nil then
                if fixture.staged.op == 'put' then
                    fixture.rows[fixture.staged.row[NAME]] = fixture.staged.row
                else
                    fixture.rows[fixture.staged.name] = nil
                end
                fixture.staged = nil
            end
        end,
        rollback = function()
            fixture.open = false
            fixture.staged = nil
            fixture.rollbacks = fixture.rollbacks + 1
        end,
    }
    -- The core looks these up on the box table when it runs, so they go
    -- there, by field name, and restore puts back exactly what the table
    -- held before: while box is unconfigured those fields raise instead
    -- of holding a value, which rawget sees past.
    local replaced = {}
    for field, primitive in pairs(primitives) do
        replaced[field] = rawget(box, field)
        box[field] = primitive
    end
    fixture.restore = function()
        for field in pairs(primitives) do
            box[field] = replaced[field]
        end
    end
    return fixture
end

-- staged_acquire runs one acquire attempt whose commit refuses with a
-- conflict abort and hands back the tuple the attempt staged: the row as
-- the core decided it, without a real engine.
local function staged_acquire(rows, name, ttl, token, ...)
    local fixture = txn_stub(rows)
    fixture.always_abort = true
    pcall(core.acquire, name, ttl, {token = token, timeout = ...})
    local staged = fixture.staged
    fixture.restore()
    return staged.row
end

-- test_acquire_stamps_wall_clock checks that an acquire writes the epoch
-- clock into the row: acquired_at sits within the acquire, the lease spans
-- exactly the requested ttl, and a value below 1e9 - a monotonic reading
-- on this machine - is not a wall-clock stamp.
function g.test_acquire_stamps_wall_clock()
    local started = fiber.time()
    local row = staged_acquire(nil, 'k', 60, 'T')
    local finished = fiber.time()

    t.assert(row[EXPIRES_AT] >= 1e9,
             ('expires_at must be an epoch reading, got %s'):format(row[EXPIRES_AT]))
    t.assert(row[ACQUIRED_AT] >= 1e9,
             ('acquired_at must be an epoch reading, got %s'):format(row[ACQUIRED_AT]))
    t.assert(row[ACQUIRED_AT] >= started and row[ACQUIRED_AT] <= finished,
             ('acquired_at must sit inside the acquire, %s vs [%s, %s]')
             :format(row[ACQUIRED_AT], started, finished))
    t.assert(math.abs(row[EXPIRES_AT] - row[ACQUIRED_AT] - 60) < 1e-3,
             ('the lease spans the ttl to well under a millisecond, off by %s s')
             :format(row[EXPIRES_AT] - row[ACQUIRED_AT] - 60))
end

-- test_expiry_verdicts_read_the_clock_they_stamp checks that the row's
-- expires_at and the core's verdict share one unit: a row stamped with an
-- epoch deadline 300 s ahead is held (its own token releases it, a foreign
-- token gets STALE_TOKEN) and a row stamped one second before the epoch
-- clock is inert (release reports NOT_FOUND, a foreign acquire takes it
-- over). Were either side still reading a monotonic source, both verdicts
-- would come out wrong.
function g.test_expiry_verdicts_read_the_clock_they_stamp()
    local epoch_now = fiber.time()
    local held = txn_stub({k = {'k', 'T', epoch_now + 300, epoch_now - 1}})
    local ok_foreign, foreign = pcall(core.release, 'k', 'X')
    local ok_own, released = pcall(core.release, 'k', 'T')
    held.restore()
    t.assert(not ok_foreign, 'a foreign token must not release a live lock')
    t.assert(errors.is(foreign, errors.STALE_TOKEN),
             ('a foreign token on a live lock must answer STALE_TOKEN, got %s/%s')
             :format(tostring(foreign.type), tostring(foreign.code)))
    t.assert(ok_own, ('an epoch-stamped live lock must release, got: %s'):format(tostring(released)))

    local inert = txn_stub({k = {'k', 'T', epoch_now - 1, epoch_now - 2}})
    local ok_inert, expired = pcall(core.release, 'k', 'T')
    inert.restore()
    t.assert(not ok_inert, 'an inert row must not release')
    t.assert(errors.is(expired, errors.NOT_FOUND),
             ('an inert row must answer NOT_FOUND, got %s/%s')
             :format(tostring(expired.type), tostring(expired.code)))

    local takeover = staged_acquire({k = {'k', 'T', epoch_now - 1, epoch_now - 2}},
                                    'k', 30, 'W')
    t.assert_equals(takeover[TOKEN], 'W', 'an inert row is taken over by a foreign token')
end

-- test_wall_clock_refresh_moves_the_lease_keeps_acquired_at checks that
-- the refresh rule is untouched by the new unit: re-acquiring with the
-- row's own token returns that token, pushes expires_at a ttl ahead of the
-- wall clock, and keeps acquired_at exactly as it was.
function g.test_wall_clock_refresh_moves_the_lease_keeps_acquired_at()
    local acquired = fiber.time() - 7
    local rows = {k = {'k', 'T', acquired + 30, acquired}}
    local row = staged_acquire(rows, 'k', 45, 'T')
    local now = fiber.time()

    t.assert_equals(row[TOKEN], 'T', 'a refresh never mints a second token')
    t.assert_equals(row[ACQUIRED_AT], acquired, 'a refresh keeps the original acquired_at')
    t.assert(math.abs(row[EXPIRES_AT] - now - 45) < 1e-3,
             ('the refreshed lease runs an ttl from the wall clock, got %s vs %s')
             :format(row[EXPIRES_AT], now + 45))
    t.assert_equals(rows.k[TOKEN], 'T')
end

-- test_a_collected_row_is_indistinguishable_from_absent checks that a name
-- whose row was collected grants exactly like never-taken state: an acquire
-- carrying the pre-collection token adopts it, so the token survives the
-- collector.
function g.test_a_collected_row_is_indistinguishable_from_absent()
    local rows = {}
    local first = staged_acquire(rows, 'k', 30, 'T')
    t.assert_equals(first[TOKEN], 'T')
    rows.k = nil -- what collecting the inert row leaves behind.

    local row = staged_acquire(rows, 'k', 30, 'T')
    t.assert_equals(row[TOKEN], 'T', 'the caller token is adopted over an absent row')
end

-- expiry_space_stub puts the spaces it is given under box.space and hands
-- back a restorer. The writes go through a dynamic key, the way the
-- transaction stub reaches the same fields, because box.space is a
-- read-only field of box to a static reader.
local function expiry_space_stub(spaces)
    local primitives = {space = spaces}
    local replaced = {}
    for field, value in pairs(primitives) do
        replaced[field] = rawget(box, field)
        box[field] = value
    end
    return function()
        for field in pairs(primitives) do
            box[field] = replaced[field]
        end
    end
end

-- expiry_index_stub installs a fake lock space whose expiry index behaves
-- like the real one for one pass: pairs hands tuples out in expiry order
-- and take_while keeps the leading run its verdict accepts, stopping at the
-- first tuple it rejects without consulting anything past it. The fixture
-- records consulted, the number of tuples the verdict saw, and from_key and
-- from_opts, where the pass asked the scan to begin.
local function expiry_index_stub(rows)
    local fixture = {consulted = 0, from_key = false, from_opts = nil}

    local index = {}
    function index.pairs(_, start_key, opts)
        fixture.from_key = start_key
        fixture.from_opts = opts
        return {
            take_while = function(_, verdict)
                local kept = {}
                for _, row in ipairs(rows) do
                    fixture.consulted = fixture.consulted + 1
                    if not verdict(row) then
                        break
                    end
                    kept[#kept + 1] = row
                end
                local cursor = 0
                -- The real iterator hands its own object as the state,
                -- which is why callers write `for _, tuple in ...`.
                return function()
                    cursor = cursor + 1
                    if kept[cursor] == nil then
                        return nil
                    end
                    return kept, kept[cursor]
                end
            end
        }
    end

    fixture.restore = expiry_space_stub({dlm_locks = {index = {expires_at_idx = index}}})
    return fixture
end

-- test_the_cutter_hands_back_the_dead_prefix checks that a pass over the
-- expiry index stops at the first lease that was alive when it began: the
-- rows that died before the cut are handed out in expiry order, the first
-- live row ends the pass and is never handed out, and nothing behind it is
-- consulted. It also pins where the scan starts, because a cut bounds the
-- work only when the scan begins at the earliest expiry.
function g.test_the_cutter_hands_back_the_dead_prefix()
    local now = fiber.time()
    local stub = expiry_index_stub({
        {'a', 'A', now - 3, now - 10},
        {'b', 'B', now - 2, now - 10},
        {'c', 'C', now - 1, now - 10},
        {'d', 'D', now + 30, now},
        {'e', 'E', now + 60, now},
    })

    local iterator = core.iterate_expired({space = 'dlm_locks'})

    local names = {}
    for _, row in iterator do
        names[#names + 1] = row[NAME]
    end
    stub.restore()
    t.assert_equals(names, {'a', 'b', 'c'},
                    'the pass hands back exactly the rows that died before the cut')
    t.assert_equals(stub.consulted, 4,
                    'the cut ends at the first live lease and reads no further')
    t.assert_is(stub.from_key, nil, 'the pass starts at the earliest expiry')
    t.assert_equals(stub.from_opts.iterator, 'ALL', 'the pass walks the expiry order')
end

-- test_the_cutter_bounds_the_space_the_task_names checks that the cut
-- applies to the space the task declares rather than to a hard-coded one:
-- the task table and a bare space name both select it, and a space without
-- an expiry index is an error the caller hears, not a silent empty pass.
function g.test_the_cutter_bounds_the_space_the_task_names()
    local now = fiber.time()
    local stub = expiry_index_stub({{'a', 'A', now - 1, now - 5}})
    local by_name = core.iterate_expired('dlm_locks')
    stub.restore()

    local seen = 0
    for _, row in by_name do
        assert(row[NAME] == 'a')
        seen = seen + 1
    end
    t.assert_equals(seen, 1, 'a bare space name selects the same space as the task table')

    local restore = expiry_space_stub({other_locks = {index = {}}})
    local ok, err = pcall(core.iterate_expired, {space = 'other_locks'})
    restore()
    t.assert(not ok, ('a space without an expiry index must raise, got: %s'):format(tostring(err)))
end

-- test_a_conflict_aborted_attempt_re_runs_into_a_grant checks that an
-- aborted transaction is not an answer: the attempt that lost to it
-- decides again and the caller gets the grant it asked for. Both
-- transactions carry the same isolation and sync flags, because a re-run
-- may not be cheaper than the attempt it replaces.
function g.test_a_conflict_aborted_attempt_re_runs_into_a_grant()
    local fixture = txn_stub()
    fixture.abort_on = {[1] = true}

    local ok, res = pcall(core.acquire, 'k', 30, {token = 'T'})

    fixture.restore()
    t.assert(ok, ('the re-run must answer the grant, got: %s'):format(tostring(res)))
    t.assert_equals(res.token, 'T')
    t.assert_equals(fixture.commits, 2, 'the abort costs an attempt, not the CALL')
    t.assert_equals(fixture.rows.k[TOKEN], 'T', 'the re-run wrote the row')
    t.assert_equals(#fixture.begins, 2, 'one transaction per attempt')
    for _, options in ipairs(fixture.begins) do
        t.assert_equals(options.is_sync, true, 'a re-run is still a sync write')
        t.assert_equals(options.txn_isolation, READ_CONFIRMED,
                        'a re-run reads at the same isolation')
    end
end

-- test_a_conflict_aborted_acquire_at_no_patience_reports_in_use checks
-- that the one re-run a write without patience is owed is decided by the
-- fresh read and not by the abort: the caller loses to the row the rival
-- committed and reports IN_USE after exactly two attempts.
function g.test_a_conflict_aborted_acquire_at_no_patience_reports_in_use()
    local fixture = txn_stub()
    fixture.abort_on = {[1] = true}
    local now = fiber.time()
    fixture.rival = {'k', 'W', now + 30, now}

    local ok, err = pcall(core.acquire, 'k', 30, {token = 'T', timeout = 0})

    fixture.restore()
    t.assert(not ok, 'an acquire that lost the race must raise')
    t.assert(errors.is(err, errors.IN_USE),
             ('the loser reports IN_USE, got %s/%s')
             :format(tostring(err.type), tostring(err.code)))
    t.assert_equals(fixture.commits, 2, 'a write without patience spends one re-run')
    t.assert_equals(fixture.rows.k[TOKEN], 'W', 'the rival keeps the row it committed')
end

-- test_a_second_abort_of_a_one_shot_acquire_reaches_the_caller checks
-- the boundary of that re-run: with no patience left to spend, a second
-- identical abort is reported as the core error it is rather than dressed
-- up as an outcome the service invented.
function g.test_a_second_abort_of_a_one_shot_acquire_reaches_the_caller()
    local fixture = txn_stub()
    fixture.always_abort = true

    local ok, err = pcall(core.acquire, 'k', 30, {token = 'T', timeout = 0})

    fixture.restore()
    t.assert(not ok, 'the acquire must raise')
    t.assert_equals(type(err), 'cdata', 'the core error object reaches the caller')
    t.assert_equals(err.code, CONFLICT, 'the honest answer is the abort itself')
    t.assert_equals(fixture.commits, 2, 'one re-run, then report')
end

-- test_a_waiting_acquire_absorbs_aborts_until_patience_runs_out checks
-- that a caller who asked to wait never meets the abort: an attempt lost
-- to one is followed by another at the next poll tick, and the wait ends
-- the way a lost wait always ends.
function g.test_a_waiting_acquire_absorbs_aborts_until_patience_runs_out()
    local fixture = txn_stub()
    fixture.always_abort = true

    local started = fiber.time()
    local ok, err = pcall(core.acquire, 'k', 30, {token = 'T', timeout = 1})
    local elapsed = fiber.time() - started

    fixture.restore()
    t.assert(not ok, 'a lost wait must raise')
    t.assert(errors.is(err, errors.IN_USE),
             ('a waiting caller sees IN_USE and never the abort, got %s/%s')
             :format(tostring(err.type), tostring(err.code)))
    t.assert(elapsed >= 1, ('patience is spent in full, only %.3f s passed'):format(elapsed))
    t.assert(fixture.commits >= 5,
             ('every poll tick buys another attempt, only %d ran'):format(fixture.commits))
end

-- test_a_waiting_acquire_takes_the_lock_its_aborted_attempt_missed
-- checks what the re-run is for: the rival that aborted the first
-- attempt is not the lock's holder, and the next attempt reads past it
-- and takes the lock.
function g.test_a_waiting_acquire_takes_the_lock_its_aborted_attempt_missed()
    local fixture = txn_stub()
    fixture.abort_on = {[1] = true}
    local now = fiber.time()
    fixture.rival = {'k', 'W', now + 1, now}

    local started = fiber.time()
    local ok, res = pcall(core.acquire, 'k', 30, {token = 'T', timeout = 2})
    local elapsed = fiber.time() - started

    fixture.restore()
    t.assert(ok, ('the waiting caller must win, got: %s'):format(tostring(res)))
    t.assert_equals(res.token, 'T')
    t.assert(elapsed >= 1, ('the takeover waits for the rival lease, %.3f s'):format(elapsed))
    t.assert(fixture.commits >= 3, ('the loop re-decides until the lease dies, %d attempts')
                 :format(fixture.commits))
    t.assert_equals(fixture.rows.k[TOKEN], 'T', 'the row names the winner of the wait')
end

-- test_a_conflict_aborted_release_re_runs_the_write checks that a
-- release whose transaction aborted completes on the re-run: the write is
-- re-decided against the newer committed state and the row really goes.
function g.test_a_conflict_aborted_release_re_runs_the_write()
    local now = fiber.time()
    local fixture = txn_stub({k = {'k', 'T', now + 30, now}})
    fixture.abort_on = {[1] = true}

    local ok, res = pcall(core.release, 'k', 'T')

    fixture.restore()
    t.assert(ok, ('the re-run must complete the release, got: %s'):format(tostring(res)))
    t.assert(res == nil, 'a released lock returns nothing')
    t.assert_equals(fixture.commits, 2, 'a one-shot write spends one re-run')
    t.assert_equals(fixture.rows.k, nil, 'the re-run deleted the row')
end

-- test_a_second_abort_of_a_release_reaches_the_caller checks that a
-- one-shot write spends no patience on an engine race: the second
-- identical abort is the core's to hear.
function g.test_a_second_abort_of_a_release_reaches_the_caller()
    local now = fiber.time()
    local fixture = txn_stub({k = {'k', 'T', now + 30, now}})
    fixture.always_abort = true

    local ok, err = pcall(core.release, 'k', 'T')

    fixture.restore()
    t.assert(not ok, 'the release must raise')
    t.assert_equals(err.code, CONFLICT, 'the abort is what the caller hears')
    t.assert_equals(fixture.commits, 2, 'one re-run is all a one-shot write spends')
    t.assert_equals(fixture.rows.k[TOKEN], 'T', 'an unfinished release leaves the row alone')
end

-- test_a_sync_queue_failure_is_not_an_abort checks that the re-run rule
-- stays inside the conflict class: the unclaimed-queue failure is the
-- core's own answer, and neither a one-shot write nor a waiting caller
-- spends a re-run or its patience on it.
function g.test_a_sync_queue_failure_is_not_an_abort()
    local now = fiber.time()
    local one_shot = txn_stub({k = {'k', 'T', now + 30, now}})
    one_shot.always_abort = true
    one_shot.abort_with = function()
        return box.error(SYNC_QUEUE_UNCLAIMED)
    end

    local ok, err = pcall(core.release, 'k', 'T')

    one_shot.restore()
    t.assert(not ok, 'the release must raise')
    t.assert_equals(err.code, SYNC_QUEUE_UNCLAIMED, 'the queue failure passes through')
    t.assert_equals(one_shot.commits, 1, 'a core failure that is not an abort is not retried')

    local waiting = txn_stub()
    waiting.always_abort = true
    waiting.abort_with = function()
        return box.error(SYNC_QUEUE_UNCLAIMED)
    end

    local started = fiber.time()
    ok, err = pcall(core.acquire, 'k', 30, {token = 'T', timeout = 5})
    local elapsed = fiber.time() - started

    waiting.restore()
    t.assert(not ok, 'the acquire must raise')
    t.assert_equals(err.code, SYNC_QUEUE_UNCLAIMED, 'the queue failure passes through')
    t.assert_equals(waiting.commits, 1, 'a waiting acquire does not poll a queue failure')
    t.assert(elapsed < 1, ('the failure is answered at once, %.3f s passed'):format(elapsed))
end

