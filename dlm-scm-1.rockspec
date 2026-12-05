rockspec_format = "3.0"
package = 'dlm'
version = 'scm-1'

description = {
    summary = 'Cluster-wide exclusive locks for Tarantool 3 applications',
    detailed = [[
        dlm module provides Distributed Lock Manager
        for Tarantool 3.
    ]],
    license = 'Beerware',
    maintainer = 'Oleg Jukovec',
}

dependencies = {
    'tarantool >= 3.3.1',
}

source = {
    url = 'git+https://github.com/oleg-jukovec/dlm.git',
    branch = 'master',
}

build = {
    type = 'none',
    install = {
        lua = {
            ['dlm.init'] = 'dlm/init.lua',
            ['dlm.core'] = 'dlm/core.lua',
            ['dlm.errors'] = 'dlm/errors.lua',
            ['dlm.metrics'] = 'dlm/metrics.lua',
            ['dlm.version'] = 'dlm/version.lua',
            ['roles.dlm'] = 'roles/dlm.lua',
        },
    },
}
