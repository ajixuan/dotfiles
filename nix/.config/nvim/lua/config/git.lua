local function commit_url_under_cursor()
  local word = vim.fn.expand('<cword>')
  if not word:match('^%x+$') or #word < 7 then
    vim.notify('Not a commit hash under cursor: ' .. word, vim.log.levels.WARN)
    return
  end

  local buf_dir = vim.fn.expand('%:p:h')
  if buf_dir == '' then buf_dir = vim.fn.getcwd() end

  local sha = vim.fn.systemlist({ 'git', '-C', buf_dir, 'rev-parse', word })[1]
  if vim.v.shell_error ~= 0 or not sha or sha == '' then
    vim.notify('git rev-parse failed for ' .. word, vim.log.levels.WARN)
    return
  end

  local remote = vim.fn.systemlist({ 'git', '-C', buf_dir, 'remote', 'get-url', 'origin' })[1]
  if vim.v.shell_error ~= 0 or not remote or remote == '' then
    vim.notify('No origin remote', vim.log.levels.WARN)
    return
  end

  local base
  local host, path = remote:match('^git@([^:]+):(.+)$')
  if host then
    path = path:gsub('%.git$', '')
    if host == 'ssh.dev.azure.com' then
      local org, proj, repo = path:match('^v3/([^/]+)/([^/]+)/(.+)$')
      if org then
        base = string.format('https://dev.azure.com/%s/%s/_git/%s', org, proj, repo)
      end
    else
      base = string.format('https://%s/%s', host, path)
    end
  else
    local url = remote:gsub('^ssh://', 'https://'):gsub('^git://', 'https://')
    url = url:gsub('%.git$', '')
    url = url:gsub('^(https?://)[^/@]+@', '%1')
    base = url
  end

  if not base then
    vim.notify('Could not parse remote: ' .. remote, vim.log.levels.WARN)
    return
  end

  local segment = base:match('bitbucket%.org') and 'commits' or 'commit'
  local url = string.format('%s/%s/%s', base, segment, sha)

  vim.fn.setreg('+', url)
  vim.fn.setreg('*', url)
  vim.notify(url)
end

vim.keymap.set('n', '<leader>gy', commit_url_under_cursor,
  { desc = 'Yank commit URL for hash under cursor' })

-- git diff args for one file. Untracked files have nothing to diff against
-- in the index, so show them as all-added (diff against /dev/null).
-- <file> is relative to <root>.
local function file_diff_args(root, file, staged)
  if staged then return { 'diff', '--staged', '--', file } end
  vim.fn.system({ 'git', '-C', root, 'ls-files', '--error-unmatch', '--', file })
  if vim.v.shell_error ~= 0 then
    return { 'diff', '--no-index', '--', '/dev/null', file }
  end
  return { 'diff', '--', file }
end

-- Show a file's diff in the current window (replacing the file view);
-- q switches back to the previous buffer and throws the diff away.
-- Without <file>, uses the current buffer's file.
local function diff_current_file(staged, root, file)
  if not file then
    local path = vim.fn.expand('%:p')
    if path == '' then
      vim.notify('No file in current buffer', vim.log.levels.WARN)
      return
    end
    root = vim.trim(vim.fn.system({ 'git', '-C', vim.fn.fnamemodify(path, ':h'), 'rev-parse', '--show-toplevel' }))
    if vim.v.shell_error ~= 0 then
      vim.notify('Not in a git repo: ' .. path, vim.log.levels.WARN)
      return
    end
    file = path
  end

  local win = vim.api.nvim_get_current_win()
  local prev = vim.api.nvim_get_current_buf()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = 'wipe'
  vim.api.nvim_win_set_buf(win, buf)

  local cmd = { 'git', '-c', 'delta.side-by-side=false' }
  local args = file_diff_args(root, file, staged)
  table.insert(args, 2, '--no-ext-diff')
  vim.list_extend(cmd, args)
  vim.fn.jobstart(cmd, { term = true, cwd = root })
  local function back()
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_buf_is_valid(prev) then
      vim.api.nvim_win_set_buf(win, prev)
    end
  end
  vim.keymap.set({ 'n', 't' }, 'q', back, { buffer = buf, nowait = true, silent = true })
  vim.cmd('startinsert')
end

vim.keymap.set('n', '<leader>gd', function() diff_current_file(false) end,
  { desc = 'Show git diff of current file' })
vim.keymap.set('n', '<leader>gD', function() diff_current_file(true) end,
  { desc = 'Show git diff --staged of current file' })

-- Telescope picker of files with unstaged changes (modified, deleted,
-- untracked). The preview shows each file's unstaged diff; <CR> opens the
-- file and shows that diff in the window (q goes back to the file).
local function pick_unstaged()
  local start = vim.fn.expand('%:p:h')
  if start == '' or vim.fn.isdirectory(start) == 0 then start = vim.fn.getcwd() end
  local root = vim.trim(vim.fn.system({ 'git', '-C', start, 'rev-parse', '--show-toplevel' }))
  if vim.v.shell_error ~= 0 then
    vim.notify('Not in a git repo', vim.log.levels.WARN)
    return
  end

  local entries = {}
  local function add(lines, label)
    for _, f in ipairs(lines) do
      if f ~= '' then table.insert(entries, { file = f, label = label }) end
    end
  end
  add(vim.fn.systemlist({ 'git', '-C', root, 'diff', '--name-only', '--diff-filter=d' }), 'M')
  add(vim.fn.systemlist({ 'git', '-C', root, 'diff', '--name-only', '--diff-filter=D' }), 'D')
  add(vim.fn.systemlist({ 'git', '-C', root, 'ls-files', '--others', '--exclude-standard' }), '?')
  if #entries == 0 then
    vim.notify('No unstaged changes in ' .. root)
    return
  end

  local pickers = require('telescope.pickers')
  local finders = require('telescope.finders')
  local previewers = require('telescope.previewers')
  local putils = require('telescope.previewers.utils')
  local actions = require('telescope.actions')
  local action_state = require('telescope.actions.state')
  local conf = require('telescope.config').values

  pickers.new({}, {
    prompt_title = 'Unstaged changes (M modified, D deleted, ? untracked)',
    finder = finders.new_table({
      results = entries,
      entry_maker = function(e)
        return { value = e, display = e.label .. '  ' .. e.file, ordinal = e.file }
      end,
    }),
    sorter = conf.generic_sorter({}),
    previewer = previewers.new_buffer_previewer({
      title = 'Unstaged diff',
      define_preview = function(self, entry)
        local cmd = vim.list_extend({ 'git', '--no-pager' }, file_diff_args(root, entry.value.file, false))
        putils.job_maker(cmd, self.state.bufnr, {
          value = entry.value.file,
          bufname = self.state.bufname,
          cwd = root,
          callback = function(bufnr)
            if vim.api.nvim_buf_is_valid(bufnr) then putils.highlighter(bufnr, 'diff') end
          end,
        })
      end,
    }),
    attach_mappings = function(prompt_bufnr)
      actions.select_default:replace(function()
        local sel = action_state.get_selected_entry()
        actions.close(prompt_bufnr)
        if not sel then return end
        local path = root .. '/' .. sel.value.file
        -- open the file first (unless deleted) so q lands back on it
        if vim.fn.filereadable(path) == 1 then vim.cmd('edit ' .. vim.fn.fnameescape(path)) end
        diff_current_file(false, root, sel.value.file)
      end)
      return true
    end,
  }):find()
end

vim.keymap.set('n', '<leader>gs', pick_unstaged, { desc = 'Pick a file with unstaged changes and show its diff' })

-- Full-file blame: scroll-bound side panel with one blame entry per line.
-- Press q in the panel to close it. Inline blame comes from git-blame.nvim.
local function blame_file()
  local src = vim.api.nvim_get_current_buf()
  local file = vim.api.nvim_buf_get_name(src)
  if file == '' then return end
  local out = vim.fn.systemlist({ 'git', '-C', vim.fn.fnamemodify(file, ':h'), 'blame',
    '--date=short', '-w', '--', file })
  if vim.v.shell_error ~= 0 then
    vim.notify('git blame failed: ' .. table.concat(out, '\n'), vim.log.levels.WARN)
    return
  end
  local lines, width = {}, 0
  for _, l in ipairs(out) do
    -- strip the trailing "<lineno>) <code>" so only the blame info remains
    local info = l:match('^(.-)%s+%d+%) ') or l
    info = info:gsub('%(', ''):gsub('%s+$', '')
    lines[#lines + 1] = info
    width = math.max(width, vim.fn.strdisplaywidth(info))
  end
  local src_win = vim.api.nvim_get_current_win()
  local view = vim.fn.winsaveview()
  vim.cmd('vertical leftabove new')
  local buf = vim.api.nvim_get_current_buf()
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].buftype, vim.bo[buf].bufhidden = 'nofile', 'wipe'
  vim.bo[buf].modifiable = false
  local win = vim.api.nvim_get_current_win()
  vim.wo[win].number, vim.wo[win].wrap, vim.wo[win].foldcolumn = false, false, '0'
  vim.api.nvim_win_set_width(win, math.min(width + 1, 70))
  for _, w in ipairs({ win, src_win }) do vim.wo[w].scrollbind = true end
  vim.cmd('syncbind')
  vim.api.nvim_win_call(win, function() vim.fn.winrestview({ topline = view.topline, lnum = view.lnum }) end)
  vim.keymap.set('n', 'q', function()
    vim.wo[src_win].scrollbind = false
    vim.api.nvim_win_close(win, true)
  end, { buffer = buf, nowait = true, silent = true })
  vim.api.nvim_set_current_win(src_win)
end

vim.keymap.set('n', '<leader>gb', blame_file, { desc = 'Git blame every line (side panel)' })
vim.keymap.set('n', '<leader>gi', '<cmd>GitBlameToggle<cr>', { desc = 'Toggle inline git blame' })
vim.keymap.set('n', '<leader>gB', '<cmd>GitBlameOpenCommitURL<cr>',
  { desc = 'Open blamed commit of current line in browser' })
