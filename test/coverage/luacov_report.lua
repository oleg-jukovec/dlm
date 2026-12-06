-- The luacov config for the report of test/coverage/run.sh: the shipped
-- module and role only, no harness and no third-party rock. The stats and
-- report names are the luacov defaults, which the run reads and writes in
-- the repository root.
--
-- luacov strips the .lua suffix off stats names before matching a pattern,
-- and the merged stats names are absolute paths, so a pattern anchors at
-- the tail.
return {
    include = {
        '/dlm/core$',
        '/dlm/errors$',
        '/dlm/init$',
        '/dlm/metrics$',
        '/dlm/version$',
        '/roles/dlm$',
    },
}
