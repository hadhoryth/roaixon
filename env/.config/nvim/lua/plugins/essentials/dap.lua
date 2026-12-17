-- VS Code-style Rust debugging:
--   nvim-dap              debugger client
--   codelldb              adapter (installed through Mason)
--   nvim-dap-ui           Variables / Watch / Call Stack / Breakpoints on the right, console at the bottom
--   nvim-dap-virtual-text inline variable values
--
-- Keymaps use the <leader>b prefix because <leader>d is "delete to void"
-- in remap.lua (any <leader>d* map would make it wait on timeoutlen).
-- Jump to the window whose buffer has the given filetype
local function focus(filetype, insert)
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.bo[vim.api.nvim_win_get_buf(win)].filetype == filetype then
            vim.api.nvim_set_current_win(win)
            if insert then
                vim.cmd.startinsert()
            end
            return
        end
    end
    vim.notify('Debugger window not open (start a session or press <leader>bu)', vim.log.levels.WARN)
end

-- Run a cargo command with `--message-format=json`, extract matching executables,
-- and pass the chosen path (or nil on failure/cancel) to `on_done`.
local function cargo_build(cmd, filter, opts, on_done)
    -- Force full debuginfo: recent nightly cargo defaults the dev/test profile to
    -- line-tables-only, which keeps breakpoints working but drops all locals.
    local env = vim.tbl_extend('force', opts.env or {}, {
        CARGO_PROFILE_DEV_DEBUG = 'full',
        CARGO_PROFILE_TEST_DEBUG = 'full',
    })

    vim.system(cmd, { text = true, cwd = opts.cwd, env = env }, vim.schedule_wrap(function(res)
        local artifacts, errors = {}, {}
        for _, line in ipairs(vim.split(res.stdout or '', '\n', { trimempty = true })) do
            local decoded, msg = pcall(vim.json.decode, line)
            if decoded and type(msg) == 'table' then
                if msg.reason == 'compiler-artifact'
                    and type(msg.executable) == 'string'
                    and filter(msg) then
                    local name = msg.target and msg.target.name or vim.fs.basename(msg.executable)
                    local kind = msg.target and type(msg.target.kind) == 'table' and msg.target.kind[1] or 'bin'
                    table.insert(artifacts, {
                        path = msg.executable,
                        label = string.format('%s (%s)', name, kind),
                    })
                elseif msg.reason == 'compiler-message' and msg.message and msg.message.level == 'error' then
                    table.insert(errors, msg.message.rendered)
                end
            end
        end

        if res.code ~= 0 then
            local details = #errors > 0 and table.concat(errors, '\n') or (res.stderr or '')
            vim.notify('cargo build failed:\n' .. details, vim.log.levels.ERROR)
            on_done(nil)
            return
        end
        if #artifacts == 0 then
            vim.notify('cargo produced no executable to debug', vim.log.levels.ERROR)
            on_done(nil)
            return
        end
        if #artifacts == 1 then
            on_done(artifacts[1].path)
            return
        end

        vim.ui.select(artifacts, {
            prompt = opts.prompt or 'Executable to debug',
            format_item = function(item) return item.label end,
        }, function(choice)
            on_done(choice and choice.path or nil)
        end)
    end))
end

local function cargo_pick_program(cmd, filter, label, prompt)
    return function()
        local dap = require('dap')
        vim.notify(label .. '...', vim.log.levels.INFO)
        return coroutine.create(function(dap_co)
            cargo_build(cmd, filter, { prompt = prompt }, function(exe)
                coroutine.resume(dap_co, exe or dap.ABORT)
            end)
        end)
    end
end

local function prompt_test_args()
    local dap = require('dap')
    return coroutine.create(function(dap_co)
        -- Schedule so nvim-dap yields before synchronous vim.ui.input calls back
        vim.schedule(function()
            vim.ui.input({ prompt = 'Test filter (empty = all): ' }, function(input)
                if input == nil then
                    coroutine.resume(dap_co, dap.ABORT)
                    return
                end
                local args = vim.split(vim.trim(input), '%s+', { trimempty = true })
                if not vim.tbl_contains(args, '--nocapture') then
                    table.insert(args, '--nocapture')
                end
                coroutine.resume(dap_co, args)
            end)
        end)
    end)
end

local function is_test_runnable(r)
    if type(r) ~= 'table' or r.kind ~= 'cargo' or type(r.args) ~= 'table' then
        return false
    end
    local cargo_args = r.args.cargoArgs
    if type(cargo_args) ~= 'table' or cargo_args[1] ~= 'test' then
        return false
    end
    return not vim.tbl_contains(cargo_args, '--doc')
end

local function launch_test_runnable(runnable)
    local rargs = runnable.args
    local cmd = { 'cargo' }
    vim.list_extend(cmd, rargs.cargoArgs)
    if type(rargs.cargoExtraArgs) == 'table' then
        vim.list_extend(cmd, rargs.cargoExtraArgs)
    end
    if not vim.tbl_contains(cmd, '--no-run') then
        table.insert(cmd, '--no-run')
    end
    table.insert(cmd, '--message-format=json')

    vim.notify('Building ' .. (runnable.label or 'test') .. '...', vim.log.levels.INFO)

    cargo_build(
        cmd,
        function(msg) return msg.profile and msg.profile.test == true end,
        {
            cwd = rargs.workspaceRoot,
            env = type(rargs.environment) == 'table' and rargs.environment or nil,
            prompt = 'Test binary to debug',
        },
        function(exe)
            if not exe then
                return
            end

            -- Replace `--show-output` with `--nocapture` so println! streams into the REPL while stepping
            local exe_args = {}
            for _, arg in ipairs(rargs.executableArgs or {}) do
                table.insert(exe_args, arg == '--show-output' and '--nocapture' or arg)
            end

            local config = {
                name = runnable.label or 'Debug test',
                type = 'codelldb',
                request = 'launch',
                program = exe,
                args = exe_args,
                cwd = rargs.workspaceRoot or vim.fn.getcwd(),
                stopOnEntry = false,
                sourceLanguages = { 'rust' },
            }
            if type(rargs.environment) == 'table' and next(rargs.environment) ~= nil then
                config.env = rargs.environment
            end

            require('dap').run(config)
        end
    )
end

-- Query rust-analyzer for the test at cursor (or pick from all tests in the file)
local function debug_test_at_cursor()
    local bufnr = vim.api.nvim_get_current_buf()
    local client = vim.lsp.get_clients({ bufnr = bufnr, name = 'rust_analyzer' })[1]
    if not client then
        vim.notify('rust_analyzer is not attached to this buffer', vim.log.levels.WARN)
        return
    end

    local function select_and_launch(tests, from_cursor)
        if #tests == 0 then
            if from_cursor then
                client:request(
                    'experimental/runnables',
                    { textDocument = vim.lsp.util.make_text_document_params(bufnr) },
                    function(err, result)
                        if err then
                            vim.notify('rust_analyzer runnables failed: ' .. (err.message or vim.inspect(err)), vim.log.levels.ERROR)
                            return
                        end
                        select_and_launch(vim.tbl_filter(is_test_runnable, result or {}), false)
                    end,
                    bufnr
                )
            else
                vim.notify('No Rust tests found in this file', vim.log.levels.WARN)
            end
            return
        end

        if #tests == 1 or (from_cursor and vim.tbl_contains(tests[1].args.executableArgs or {}, '--exact')) then
            launch_test_runnable(tests[1])
            return
        end

        vim.ui.select(tests, {
            prompt = 'Test to debug',
            format_item = function(item) return item.label end,
        }, function(choice)
            if choice then
                launch_test_runnable(choice)
            end
        end)
    end

    local params = vim.lsp.util.make_position_params(0, client.offset_encoding)
    client:request('experimental/runnables', params, function(err, result)
        if err then
            vim.notify('rust_analyzer runnables failed: ' .. (err.message or vim.inspect(err)), vim.log.levels.ERROR)
            return
        end
        select_and_launch(vim.tbl_filter(is_test_runnable, result or {}), true)
    end, bufnr)
end

return {
    'mfussenegger/nvim-dap',
    dependencies = {
        'rcarriga/nvim-dap-ui',
        'nvim-neotest/nvim-nio',
        'theHamsta/nvim-dap-virtual-text',
        'mason-org/mason.nvim',
    },
    keys = {
        -- VS Code default keys
        { '<F5>',     function() require('dap').continue() end,          desc = 'Debug: start / continue' },
        { '<S-F5>',   function() require('dap').terminate() end,         desc = 'Debug: stop' },
        { '<C-S-F5>', function() require('dap').restart() end,           desc = 'Debug: restart' },
        { '<F9>',     function() require('dap').toggle_breakpoint() end, desc = 'Debug: toggle breakpoint' },
        { '<F10>',    function() require('dap').step_over() end,         desc = 'Debug: step over' },
        { '<F11>',    function() require('dap').step_into() end,         desc = 'Debug: step into' },
        { '<S-F11>',  function() require('dap').step_out() end,          desc = 'Debug: step out' },

        -- Leader fallbacks (many terminals swallow F-keys)
        { '<leader>bc', function() require('dap').continue() end,          desc = 'Debug: start / continue' },
        { '<leader>bt', debug_test_at_cursor,                              desc = 'Debug: test under cursor' },
        { '<leader>bq', function() require('dap').terminate() end,         desc = 'Debug: stop' },
        { '<leader>bb', function() require('dap').toggle_breakpoint() end, desc = 'Debug: toggle breakpoint' },
        {
            '<leader>bB',
            function() require('dap').set_breakpoint(vim.fn.input('Condition: ')) end,
            desc = 'Debug: conditional breakpoint',
        },
        { '<leader>bn', function() require('dap').step_over() end,     desc = 'Debug: step over' },
        { '<leader>bi', function() require('dap').step_into() end,     desc = 'Debug: step into' },
        { '<leader>bo', function() require('dap').step_out() end,      desc = 'Debug: step out' },
        { '<leader>br', function() require('dap').run_to_cursor() end, desc = 'Debug: run to cursor' },
        { '<leader>bR', function() require('dap').restart() end,       desc = 'Debug: restart' },

        -- UI
        { '<leader>bu', function() require('dapui').toggle() end, desc = 'Debug: toggle UI' },
        {
            '<leader>be',
            function() require('dapui').eval() end,
            mode = { 'n', 'v' },
            desc = 'Debug: evaluate word/selection',
        },

        -- Jump to a debugger window
        {
            '<leader>b1',
            function() focus('dapui_scopes') end,
            desc = 'Debug: focus variables',
        },
        {
            '<leader>b2',
            function() focus('dap-repl', true) end,
            desc = 'Debug: focus REPL',
        },
    },

    config = function()
        local dap = require('dap')
        local dapui = require('dapui')

        -- Make sure codelldb is installed via Mason
        local ok, registry = pcall(require, 'mason-registry')
        if ok then
            registry.refresh(function()
                local pkg_ok, pkg = pcall(registry.get_package, 'codelldb')
                if pkg_ok and not pkg:is_installed() then
                    pkg:install()
                end
            end)
        end

        -- Adapter: Mason's codelldb, falling back to PATH
        local mason_codelldb = vim.fn.stdpath('data') .. '/mason/bin/codelldb'
        local codelldb = vim.fn.executable(mason_codelldb) == 1 and mason_codelldb or 'codelldb'

        dap.adapters.codelldb = {
            type = 'server',
            port = '${port}',
            executable = { command = codelldb, args = { '--port', '${port}' } },
        }

        dap.configurations.rust = {
            {
                name = 'Debug (cargo build)',
                type = 'codelldb',
                request = 'launch',
                program = cargo_pick_program(
                    { 'cargo', 'build', '--message-format=json' },
                    function(msg)
                        return msg.target
                            and type(msg.target.kind) == 'table'
                            and vim.tbl_contains(msg.target.kind, 'bin')
                    end,
                    'cargo build',
                    'Binary to debug'
                ),
                args = {},
                cwd = '${workspaceFolder}',
                stopOnEntry = false,
                sourceLanguages = { 'rust' },
            },
            {
                name = 'Debug tests (cargo test)',
                type = 'codelldb',
                request = 'launch',
                program = cargo_pick_program(
                    { 'cargo', 'test', '--no-run', '--message-format=json' },
                    function(msg) return msg.profile and msg.profile.test == true end,
                    'cargo test --no-run',
                    'Test binary to debug'
                ),
                args = prompt_test_args,
                cwd = '${workspaceFolder}',
                stopOnEntry = false,
                sourceLanguages = { 'rust' },
            },
        }

        -- Layout: variables on top, REPL below, both in the right sidebar
        dapui.setup({
            layouts = {
                {
                    position = 'right',
                    size = 60,
                    elements = {
                        { id = 'scopes', size = 0.6 }, -- local variables
                        { id = 'repl',   size = 0.4 }, -- evaluate expressions, also shows program output
                    },
                },
            },
            controls = { enabled = true, element = 'repl' }, -- clickable step/stop buttons on the REPL
        })

        dap.listeners.before.attach.dapui_config = function() dapui.open() end
        dap.listeners.before.launch.dapui_config = function() dapui.open() end
        dap.listeners.before.event_terminated.dapui_config = function() dapui.close() end
        dap.listeners.before.event_exited.dapui_config = function() dapui.close() end

        require('nvim-dap-virtual-text').setup({})

        -- Gutter signs (re-applied on colorscheme change)
        local function set_dap_highlights()
            vim.api.nvim_set_hl(0, 'DapBreakpoint', { fg = '#e51400' })
            vim.api.nvim_set_hl(0, 'DapStoppedSign', { fg = '#ffcc00' })
            vim.api.nvim_set_hl(0, 'DapStoppedLine', { bg = '#4b4b18' })
        end
        set_dap_highlights()
        vim.api.nvim_create_autocmd('ColorScheme', { callback = set_dap_highlights })

        vim.fn.sign_define('DapBreakpoint', { text = '●', texthl = 'DapBreakpoint' })
        vim.fn.sign_define('DapBreakpointCondition', { text = '◆', texthl = 'DapBreakpoint' })
        vim.fn.sign_define('DapBreakpointRejected', { text = '○', texthl = 'DapBreakpoint' })
        vim.fn.sign_define('DapStopped', {
            text = '▶',
            texthl = 'DapStoppedSign',
            linehl = 'DapStoppedLine',
            numhl = 'DapStoppedSign',
        })
    end,
}
