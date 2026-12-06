#!/bin/sh
#
# Measure the line coverage of the dlm module and role with luacov and fail
# below MIN_COVERAGE. Both suites are measured, and the two need a
# different treatment of the harness.
#
# The unit tests run inside the luatest process and tarantool's searchroot
# makes require('dlm') resolve to the source tree, so luatest's own
# --coverage records them. Integration instances boot from directories
# under ./tmp and reach dlm through the project's rock tree, and luatest's
# coverage_utils excludes '/.rocks/' paths from what it records: instance
# side execution would contribute nothing. Tarantool finds that tree by its
# own search rather than through LUA_PATH, so the tree is renamed for the
# duration of that run: the chunk names carry '/.rocks_cov/', which is not
# excluded, and merge_stats.lua maps them back onto the source files the
# tree was copied from.
#
# Every process of the run drops its stats into the covroot directory of
# the run at exit, one file per process: a luacov save rewrites the whole
# file, and the saves of a stopping cluster overlap.
#
# Needs tarantool on PATH and a .rocks tree prepared by `make deps`.
set -eu

cd "$(dirname "$0")/../.."
min_coverage=${MIN_COVERAGE:-90}

covroot=$(mktemp -d)
cp test/coverage/luacov_covroot.lua "$covroot/.luacov"
cleanup() {
    if [ -d .rocks_cov ]; then
        mv .rocks_cov .rocks
    fi
    rm -rf "$covroot"
}
trap 'cleanup' EXIT
trap 'cleanup; exit 1' INT TERM

rm -f luacov.stats.out luacov.report.out

# The unit suite, in one process.
LUATEST_LUACOV_ROOT=$covroot ./.rocks/bin/luatest --coverage test/unit

# The integration suite. The paths below are what its instances inherit:
# with no tree named .rocks left to find, an instance resolves dlm through
# them, and the entry point is the renamed tree's own luatest script.
mv .rocks .rocks_cov
LUATEST_LUACOV_ROOT=$covroot \
LUA_PATH="$PWD/.rocks_cov/share/tarantool/?.lua;$PWD/.rocks_cov/share/tarantool/?/init.lua;;" \
LUA_CPATH="$PWD/.rocks_cov/lib/tarantool/?.so;;" \
    tarantool .rocks_cov/share/tarantool/rocks/luatest/*/bin/luatest --coverage test/integration
mv .rocks_cov .rocks

# One merged stats file over source paths, then the annotated report: the
# glob lists the per-process stats files the run wrote.
tarantool -e "package.path='$PWD/.rocks/share/tarantool/?.lua;'..package.path" \
    test/coverage/merge_stats.lua "$covroot"/stats.*.out
./.rocks/bin/luacov -c test/coverage/luacov_report.lua

total=$(sed -nE 's/^Total[[:space:]]+[0-9]+[[:space:]]+[0-9]+[[:space:]]+([0-9.]+)%$/\1/p' luacov.report.out | tail -n 1)
if [ -z "$total" ]; then
    echo 'coverage: luacov.report.out holds no Total line' >&2
    exit 1
fi
echo "total coverage: $total%"
if ! awk -v total="$total" -v min="$min_coverage" 'BEGIN { exit !(total + 0 >= min + 0) }'; then
    echo "coverage $total% falls below the $min_coverage% floor" >&2
    exit 1
fi
