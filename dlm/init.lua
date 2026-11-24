--- The dlm client library.
--
-- Loaded by any code that requires it, so it has no side effects and
-- must never start or configure storage.

return {
    _VERSION = require('dlm.version'),
}
