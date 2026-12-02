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

        -- `cargo build`, then debug the produced binary
        local function cargo_build_and_pick()
            vim.notify('cargo build...', vim.log.levels.INFO)
            -- Force full debuginfo: recent nightly cargo defaults the dev profile to
            -- line-tables-only, which keeps breakpoints working but drops all locals.
            local res = vim.system({ 'cargo', 'build', '--message-format=json' }, {
                text = true,
                env = { CARGO_PROFILE_DEV_DEBUG = 'full' },
            }):wait()

            local exes, errors = {}, {}
            for _, line in ipairs(vim.split(res.stdout or '', '\n', { trimempty = true })) do
                local decoded, msg = pcall(vim.json.decode, line)
                if decoded and type(msg) == 'table' then
                    if msg.reason == 'compiler-artifact'
                        and type(msg.executable) == 'string'
                        and vim.tbl_contains(msg.target.kind, 'bin') then
                        table.insert(exes, msg.executable)
                    elseif msg.reason == 'compiler-message' and msg.message.level == 'error' then
                        table.insert(errors, msg.message.rendered)
                    end
                end
            end

            if res.code ~= 0 then
                local details = #errors > 0 and table.concat(errors, '\n') or (res.stderr or '')
                vim.notify('cargo build failed:\n' .. details, vim.log.levels.ERROR)
                return dap.ABORT
            end
            if #exes == 0 then
                vim.notify('cargo build produced no binary to debug', vim.log.levels.ERROR)
                return dap.ABORT
            end
            if #exes == 1 then
                return exes[1]
            end

            -- Several binaries in the workspace: let the user pick one
            return coroutine.create(function(dap_co)
                vim.ui.select(exes, { prompt = 'Binary to debug' }, function(choice)
                    coroutine.resume(dap_co, choice or dap.ABORT)
                end)
            end)
        end

        dap.configurations.rust = {
            {
                name = 'Debug (cargo build)',
                type = 'codelldb',
                request = 'launch',
                program = cargo_build_and_pick,
                args = {},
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
