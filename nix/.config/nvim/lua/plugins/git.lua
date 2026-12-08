return {
  {
    "kdheepak/lazygit.nvim",
    lazy = true,
    cmd = {
        "LazyGit",
        "LazyGitConfig",
        "LazyGitCurrentFile",
        "LazyGitFilter",
        "LazyGitFilterCurrentFile",
    },
    -- optional for floating window border decoration
    dependencies = {
        "nvim-lua/plenary.nvim",
    },
    -- setting the keybinding for LazyGit with 'keys' is recommended in
    -- order to load the plugin when the command is run for the first time
    keys = {
        { "<leader>lg", "<cmd>LazyGit<cr>", desc = "LazyGit" }
    },
    init = function()
      -- Called from lazygit's edit commands (lazygit/config.yml) via
      -- --remote-expr. Quit lazygit, then open the file once lazygit.nvim has
      -- closed the float and returned to the previous window.
      local pending
      local function open_pending()
        if not pending then return end
        local p = pending
        pending = nil
        vim.cmd.edit(vim.fn.fnameescape(p.path))
        if p.line then
          pcall(vim.api.nvim_win_set_cursor, 0, { p.line, 0 })
          vim.cmd("normal! zz")
        end
      end
      _G.LazygitOpen = function(path, line)
        pending = { path = path, line = line }
        local chan = LAZYGIT_BUFFER and vim.bo[LAZYGIT_BUFFER].channel
        if chan and chan > 0 then
          vim.fn.chansend(chan, "q") -- read by lazygit once the edit command returns
        else
          vim.schedule(open_pending)
        end
        return ""
      end
      vim.g.lazygit_on_exit_callback = open_pending
    end,
  },
  {
    "f-person/git-blame.nvim",
    event = "VeryLazy",
    -- Because of the keys part, you will be lazy loading this plugin.
    -- The plugin will only load once one of the keys is used.
    -- If you want to load the plugin at startup, add something like event = "VeryLazy",
    -- or lazy = false. One of both options will work.
    opts = {
        -- your configuration comes here
        -- for example
        enabled = true,  -- if you want to enable the plugin
        message_template = " <summary> • <date> • <author> • <<sha>>", -- template for the blame message, check the Message template section for more options
        date_format = "%m-%d-%Y %H:%M:%S", -- template for the date, check Date format section for more options
        virtual_text_column = 1,  -- virtual text start column, check Start virtual text at column section for more options
    },
  },
  {
    -- Highlights conflict markers and gives quick resolve mappings.
    "akinsho/git-conflict.nvim",
    version = "*",
    event = "BufReadPre",
    opts = {
      default_mappings = {
        ours = "co",
        theirs = "ct",
        none = "c0",
        both = "cb",
        next = "]x",
        prev = "[x",
      },
      default_commands = true,
      -- The plugin's own option calls vim.diagnostic.disable(), removed in
      -- nvim 0.12; that error also aborted the keymap setup. Done below instead.
      disable_diagnostics = false,
    },
    config = function(_, opts)
      require("git-conflict").setup(opts)
      vim.api.nvim_create_autocmd("User", {
        pattern = "GitConflictDetected",
        callback = function() vim.diagnostic.enable(false, { bufnr = 0 }) end,
      })
      vim.api.nvim_create_autocmd("User", {
        pattern = "GitConflictResolved",
        callback = function() vim.diagnostic.enable(true, { bufnr = 0 }) end,
      })
    end,
  },
  {
    -- 3-way merge editor: OURS | RESULT (editable) | THEIRS, plus a panel
    -- listing every conflicted file. Run during a merge/rebase/cherry-pick.
    "sindrets/diffview.nvim",
    cmd = { "DiffviewOpen", "DiffviewClose", "DiffviewFileHistory" },
    keys = {
      {
        "<leader>gm",
        function()
          if require("diffview.lib").get_current_view() then
            vim.cmd("DiffviewClose")
          else
            vim.cmd("DiffviewOpen")
          end
        end,
        desc = "Toggle merge/diff editor (diffview)",
      },
      -- Git history: commit list on the bottom, diff of the selected commit
      -- above. <Tab>/<S-Tab> step through files, q closes.
      { "<leader>gf", "<cmd>DiffviewFileHistory %<cr>", desc = "Git history of current file" },
      { "<leader>gf", ":DiffviewFileHistory<cr>", mode = "x", desc = "Git history of selected lines" },
      { "<leader>gl", "<cmd>DiffviewFileHistory<cr>", desc = "Git history of repo" },
    },
    init = function()
      -- vimrc sets nowrap globally; wrap lines in diffs only (:diffsplit,
      -- :diffthis, nvim -d). diffview windows are handled by the hook below.
      -- Windows we turned wrap on for get it restored once they leave diff
      -- mode (:diffoff doesn't fire OptionSet, so re-check on common events).
      -- scope = "local": vim.wo[win].wrap = x acts like :set and would also
      -- flip the global value, turning wrap on for every new window.
      local function set_wrap(win, value)
        vim.api.nvim_set_option_value("wrap", value, { win = win, scope = "local" })
      end
      local function sync_diff_wrap()
        for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
          if vim.wo[win].diff then
            if not vim.wo[win].wrap then
              set_wrap(win, true)
              vim.w[win].diff_wrap = true
            end
          elseif vim.w[win].diff_wrap then
            set_wrap(win, vim.go.wrap)
            vim.w[win].diff_wrap = nil
          end
        end
      end
      vim.api.nvim_create_autocmd(
        { "VimEnter", "WinEnter", "BufWinEnter", "DiffUpdated", "CursorMoved", "OptionSet" },
        {
          callback = function(args)
            if args.event == "OptionSet" and args.match ~= "diff" then return end
            sync_diff_wrap()
          end,
        }
      )
    end,
    opts = {
      hooks = {
        diff_buf_win_enter = function(_, winid)
          vim.api.nvim_set_option_value("wrap", true, { win = winid, scope = "local" })
        end,
      },
      keymaps = {
        file_panel = { { "n", "q", "<cmd>DiffviewClose<cr>", { desc = "Close diffview" } } },
        file_history_panel = { { "n", "q", "<cmd>DiffviewClose<cr>", { desc = "Close diffview" } } },
      },
      view = {
        merge_tool = {
          layout = "diff3_horizontal",
          disable_diagnostics = true,
        },
      },
    },
  },
}
