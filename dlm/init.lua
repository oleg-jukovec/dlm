--- The dlm module surface.
---
--- Requiring this module has no side effects: it runs no box.cfg,
--- starts no spaces and no fibers, and never sets a global: a global
--- `dlm` table would expose a CALL-able name that bypasses the stored
--- procedure access checks. The entries below are the core functions
--- themselves, so the in-process surface and the stored procedures
--- behind them cannot drift apart.
local core = require('dlm.core')

return {
    _VERSION = require('dlm.version'),
    init = core.init,
    free = core.free,
    acquire = core.acquire,
    release = core.release,
    iterate_expired = core.iterate_expired,
    collect_expired = core.collect_expired,
}
