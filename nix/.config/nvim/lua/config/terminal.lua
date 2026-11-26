-- Floating terminals that can be hidden and brought back with the same key.
--
--   <leader>ot  one shared terminal (started in nvim's cwd)
--   <leader>oh  one terminal per directory, started in the current file's dir
--
-- Pressing either key while a floating terminal is showing hides it; the
-- shell keeps running and the next press shows it again as you left it.
-- If the shell has exited (`exit`), the next press starts a fresh one.

local terms = {}       -- key -> terminal buffer
local float_win = nil  -- the floating window currently showing a terminal

local function is_running(buf)
    if not (buf and vim.api.nvim_buf_is_valid(buf)) then return false end
    local chan = vim.bo[buf].channel
    return chan > 0 and vim.fn.jobwait({ chan }, 0)[1] == -1
end

local function open_float(buf)
    local width = math.floor(vim.o.columns * 0.9)
    local height = math.floor(vim.o.lines * 0.9)
    float_win = vim.api.nvim_open_win(buf, true, {
        relative = "editor",
        width = width,
        height = height,
        col = math.floor((vim.o.columns - width) / 2),
        row = math.floor((vim.o.lines - height) / 2),
        border = "rounded",
        style = "minimal",
    })
    vim.wo[float_win].winhighlight = "NormalFloat:NormalFloat,FloatBorder:FloatBorder"
end

local function hide()
    if float_win and vim.api.nvim_win_is_valid(float_win) then
        vim.api.nvim_win_close(float_win, true)
    end
    float_win = nil
end

-- Show terminal <key> (creating it in <cwd> if needed), or hide it if a
-- floating terminal is already in front.
local function toggle(key, cwd)
    if float_win and vim.api.nvim_win_is_valid(float_win) then
        hide()
        return
    end

    local buf = terms[key]
    if is_running(buf) then
        open_float(buf)
    else
        if buf and vim.api.nvim_buf_is_valid(buf) then
            vim.api.nvim_buf_delete(buf, { force = true })
        end
        buf = vim.api.nvim_create_buf(false, true)
        -- Hidden, not wiped, when its window closes, so the shell survives.
        vim.bo[buf].bufhidden = "hide"
        open_float(buf)
        vim.fn.jobstart(vim.o.shell, { term = true, cwd = cwd })
        terms[key] = buf
    end
    vim.cmd("startinsert")
end

local function toggle_main()
    toggle("main", vim.fn.getcwd())
end

local function toggle_here()
    local file = vim.api.nvim_buf_get_name(0)
    local dir = (file ~= "" and vim.bo.buftype == "") and vim.fn.fnamemodify(file, ":p:h") or vim.fn.getcwd()
    toggle("dir:" .. dir, dir)
end

-- If the float is closed some other way (:q, <C-w>c), forget it.
vim.api.nvim_create_autocmd("WinClosed", {
    callback = function(args)
        if float_win and tonumber(args.match) == float_win then float_win = nil end
    end,
})

vim.api.nvim_create_user_command("ToggleFloatTerm", toggle_main, {})
vim.api.nvim_create_user_command("FloatTermHere", toggle_here, {})

vim.keymap.set("n", "<leader>ot", toggle_main, { desc = "Toggle floating terminal" })
vim.keymap.set("t", "<leader>ot", toggle_main, { desc = "Toggle floating terminal" })
vim.keymap.set("n", "<leader>oh", toggle_here, { desc = "Toggle floating terminal in file's dir" })
vim.keymap.set("t", "<leader>oh", toggle_here, { desc = "Toggle floating terminal in file's dir" })
