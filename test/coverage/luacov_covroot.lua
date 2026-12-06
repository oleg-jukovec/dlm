-- The luacov config test/coverage/run.sh drops into the covroot directory
-- of a run under the name .luacov: one statsfile per process, because a
-- luacov save rewrites the whole file and the saves of a stopping cluster
-- overlap. luatest hands every booted instance a TARANTOOL_ALIAS, and the
-- luatest process names no instance. luatest chdirs every process to
-- LUATEST_LUACOV_ROOT before loading this, and luacov resolves a relative
-- statsfile right then, so every file lands inside covroot.
return {
    statsfile = 'stats.' .. (os.getenv('TARANTOOL_ALIAS') or 'parent') .. '.out',
}
