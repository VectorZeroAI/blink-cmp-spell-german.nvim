--- blink-cmp-nuspell: asynchronous German spelling corrections and dictionary words.
--- @module 'blink.cmp'

local source = {}
source.__index = source

local uv = vim.uv or vim.loop
local MAX_OUTPUT_BUFFER = 1024 * 1024
local MAX_STDERR_BUFFER = 8192
local DEFAULT_CACHE_SIZE = 256

local active_sources = setmetatable({}, { __mode = 'k' })
local exit_autocmd_created = false
local user_commands_created = false

local function plugin_root()
  local path = debug.getinfo(1, 'S').source
  if path:sub(1, 1) == '@' then path = path:sub(2) end
  return vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(path)))
end

local function default_helper()
  local configured = vim.env.BLINK_CMP_NUSPELL_HELPER
  if configured and configured ~= '' then return configured end
  return vim.fs.joinpath(plugin_root(), 'build', 'blink-cmp-nuspell')
end

local function close_handle(handle)
  if handle and not handle:is_closing() then
    pcall(handle.close, handle)
  end
end

local function notify(message, level)
  vim.schedule(function()
    local opts = { title = 'blink-cmp-nuspell' }
    if vim.notify_once then
      vim.notify_once(message, level or vim.log.levels.ERROR, opts)
    else
      vim.notify(message, level or vim.log.levels.ERROR, opts)
    end
  end)
end

local function empty_response(callback)
  callback({
    items = {},
    is_incomplete_forward = true,
    is_incomplete_backward = true,
  })
end

local function is_integer(value)
  return type(value) == 'number'
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
    and value % 1 == 0
end

local function validate_integer(name, value, minimum, maximum)
  if not is_integer(value) or value < minimum or (maximum and value > maximum) then
    local range = maximum and (minimum .. '..' .. maximum) or ('>= ' .. minimum)
    error(('blink-cmp-nuspell: %s must be an integer in range %s'):format(name, range))
  end
end

local function copy_options(opts)
  if opts == nil then opts = {} end
  if type(opts) ~= 'table' then error('blink-cmp-nuspell: opts must be a table') end

  local config = {
    dictionary = opts.dictionary == nil and 'de_DE' or opts.dictionary,
    dictionary_aff = opts.dictionary_aff,
    dictionary_dirs = {},
    personal_dictionary = opts.personal_dictionary == nil and 'auto' or opts.personal_dictionary,
    helper = opts.helper == nil and default_helper() or opts.helper,
    max_completions = opts.max_completions == nil and 24 or opts.max_completions,
    max_suggestions = opts.max_suggestions == nil and 8 or opts.max_suggestions,
    min_keyword_length = opts.min_keyword_length == nil and 2 or opts.min_keyword_length,
    max_keyword_bytes = opts.max_keyword_bytes == nil and 96 or opts.max_keyword_bytes,
    cache_size = opts.cache_size == nil and DEFAULT_CACHE_SIZE or opts.cache_size,
    startup_timeout_ms = opts.startup_timeout_ms == nil and 30000 or opts.startup_timeout_ms,
    enable_in_context = opts.enable_in_context == nil and function() return true end or opts.enable_in_context,
  }

  if type(config.dictionary) ~= 'string' or config.dictionary == '' then
    error('blink-cmp-nuspell: dictionary must be a non-empty string')
  end
  config.dictionary = vim.fn.expand(config.dictionary)
  for _, name in ipairs({ 'dictionary_aff', 'helper' }) do
    local value = config[name]
    if value ~= nil and (type(value) ~= 'string' or value == '') then
      error('blink-cmp-nuspell: ' .. name .. ' must be a non-empty string')
    end
  end
  if type(config.enable_in_context) ~= 'function' then
    error('blink-cmp-nuspell: enable_in_context must be a function')
  end
  if config.personal_dictionary ~= false and config.personal_dictionary ~= 'auto' then
    if type(config.personal_dictionary) == 'string' then
      if config.personal_dictionary == '' then
        error('blink-cmp-nuspell: personal_dictionary must not be empty')
      end
      config.personal_dictionary = { vim.fn.expand(config.personal_dictionary) }
    elseif type(config.personal_dictionary) == 'table' then
      local paths = {}
      for index, path in ipairs(config.personal_dictionary) do
        if type(path) ~= 'string' or path == '' then
          error('blink-cmp-nuspell: personal_dictionary[' .. index .. '] must be a non-empty path')
        end
        paths[index] = vim.fn.expand(path)
      end
      config.personal_dictionary = paths
    else
      error("blink-cmp-nuspell: personal_dictionary must be 'auto', false, a path, or a list of paths")
    end
  end
  local dictionary_dirs = opts.dictionary_dirs == nil and {} or opts.dictionary_dirs
  if type(dictionary_dirs) ~= 'table' then
    error('blink-cmp-nuspell: dictionary_dirs must be a list of paths')
  end
  for index, dir in ipairs(dictionary_dirs) do
    if type(dir) ~= 'string' or dir == '' then
      error('blink-cmp-nuspell: dictionary_dirs[' .. index .. '] must be a non-empty path')
    end
    config.dictionary_dirs[index] = vim.fn.expand(dir)
  end
  if config.dictionary_aff ~= nil then
    config.dictionary_aff = vim.fn.expand(config.dictionary_aff)
  end
  if config.helper ~= nil then
    config.helper = vim.fn.expand(config.helper)
  end

  validate_integer('max_completions', config.max_completions, 0, 200)
  validate_integer('max_suggestions', config.max_suggestions, 0, 50)
  validate_integer('min_keyword_length', config.min_keyword_length, 1, 128)
  validate_integer('max_keyword_bytes', config.max_keyword_bytes, 1, 4096)
  validate_integer('cache_size', config.cache_size, 0, 8192)
  validate_integer('startup_timeout_ms', config.startup_timeout_ms, 1000, 300000)

  return config
end

local function get_keyword(ctx)
  ctx = ctx or {}
  if type(ctx.get_keyword) == 'function' then
    local ok, value = pcall(ctx.get_keyword, ctx)
    if ok and type(value) == 'string' then return value end
  end
  if type(ctx.keyword) == 'string' then return ctx.keyword end
  return ''
end

local function split_option_paths(value)
  local result, current = {}, {}
  local escaped = false
  for index = 1, #value do
    local char = value:sub(index, index)
    if escaped then
      current[#current + 1] = char
      escaped = false
    elseif char == '\\' then
      escaped = true
    elseif char == ',' then
      local path = table.concat(current)
      if path ~= '' then result[#result + 1] = path end
      current = {}
    else
      current[#current + 1] = char
    end
  end
  if escaped then current[#current + 1] = '\\' end
  local path = table.concat(current)
  if path ~= '' then result[#result + 1] = path end
  return result
end

local function get_buffer_option(bufnr, name)
  if vim.api.nvim_get_option_value then
    local ok, value = pcall(vim.api.nvim_get_option_value, name, { buf = bufnr })
    if ok then return value end
  end
  local ok, value = pcall(function() return vim.bo[bufnr][name] end)
  if ok then return value end
  return ''
end

local function absolute_path(path)
  local expanded = vim.fn.expand(path)
  if vim.fn.fnamemodify then
    local ok, absolute = pcall(vim.fn.fnamemodify, expanded, ':p')
    if ok and absolute ~= '' then expanded = absolute end
  end
  return expanded
end

local function add_to_text_spellfile(instance, word)
  local paths = instance.personal_paths or {}
  local path = paths[1]
  if not path then return false, 'no personal_dictionary path is configured' end
  if path:match('%.spl$') then
    return false, 'compiled .spl files are not writable; configure the matching .add source file'
  end
  if (vim.o and vim.o.encoding or 'utf-8'):lower() ~= 'utf-8' then
    return false, 'direct fallback writes require Neovim encoding=utf-8'
  end

  local lines = {}
  if vim.fn.filereadable(path) == 1 then
    lines = vim.fn.readfile(path)
  end
  for _, line in ipairs(lines) do
    local existing = line:gsub('/[=?!1-9]+$', '')
    if existing == word then return true end
    local encoding = line:match('^/encoding=(.+)$')
    if encoding and encoding:lower() ~= 'utf-8' and encoding:lower() ~= 'utf8' then
      return false, 'the selected spellfile declares a non-UTF-8 encoding; set spelllang and use :spellgood'
    end
  end

  vim.fn.mkdir(vim.fs.dirname(path), 'p')
  local status = vim.fn.writefile({ word }, path, 'a')
  if status ~= 0 then return false, 'could not append to ' .. path end

  -- Keep Neovim's own compiled cache in sync when it can compile the .add.
  if path:match('%.add$') then
    pcall(vim.api.nvim_cmd, { cmd = 'mkspell', bang = true, args = { path } }, {})
  end
  return true
end

local function ensure_user_commands()
  if user_commands_created or not vim.api.nvim_create_user_command then return end
  user_commands_created = true

  vim.api.nvim_create_user_command('NuspellAddWord', function(command)
    local word = command.args
    if word == nil or word == '' then word = vim.fn.expand('<cword>') end
    if type(word) ~= 'string' or word == '' or word:find('[%s%z\r\n\t]') then
      notify('NuspellAddWord expects one word (or a word under the cursor).', vim.log.levels.WARN)
      return
    end

    local native_ok, native_error = pcall(vim.api.nvim_cmd, { cmd = 'spellgood', args = { word } }, {})
    if not native_ok then
      local instance = next(active_sources)
      if not instance then return end
      instance:_refresh_personal_paths()
      local fallback_ok, fallback_error = add_to_text_spellfile(instance, word)
      if not fallback_ok then
        notify('Could not add word to the personal dictionary: ' .. tostring(fallback_error or native_error),
          vim.log.levels.ERROR)
        return
      end
    end

    for instance in pairs(active_sources) do
      instance:_refresh_personal_paths()
      instance:_send_personal_reload()
    end
  end, { nargs = '?', desc = 'Add a word to the Neovim/Nuspell personal dictionary' })

  vim.api.nvim_create_user_command('NuspellReloadPersonal', function()
    for instance in pairs(active_sources) do
      instance:_refresh_personal_paths()
      instance:_send_personal_reload()
    end
  end, { desc = 'Reload Neovim personal spellfiles in Nuspell' })
end

local function ensure_exit_autocmd()
  if exit_autocmd_created then return end
  exit_autocmd_created = true
  local group = vim.api.nvim_create_augroup('BlinkCmpNuspellWorkerCleanup', { clear = true })
  vim.api.nvim_create_autocmd('VimLeavePre', {
    group = group,
    once = true,
    callback = function()
      for instance in pairs(active_sources) do
        instance:close(true)
      end
    end,
  })
end

function source:_resolve_personal_paths(ctx)
  local configured = self.opts.personal_dictionary
  if configured == false then return {} end

  local paths = {}
  if configured ~= 'auto' then
    for _, path in ipairs(configured) do paths[#paths + 1] = absolute_path(path) end
  else
    local bufnr = ctx and (ctx.bufnr or ctx.buffer) or nil
    if type(bufnr) ~= 'number' then bufnr = vim.api.nvim_get_current_buf() end
    local spellfile = get_buffer_option(bufnr, 'spellfile')
    if type(spellfile) == 'string' and spellfile ~= '' then
      for _, path in ipairs(split_option_paths(spellfile)) do
        paths[#paths + 1] = absolute_path(path)
      end
    else
      local spelllang = get_buffer_option(bufnr, 'spelllang') or ''
      local language = spelllang:match('^%s*([^,]+)') or ''
      language = language:match('^([^_]+)') or language
      if language == '' then
        local dictionary_source = self.opts.dictionary_aff or self.opts.dictionary
        local stem = dictionary_source:gsub('%.aff$', ''):match('([^/]+)$') or 'de'
        language = stem:match('^([^_]+)') or stem
      end
      language = language:lower()
      local encoding = ((vim.o and vim.o.encoding) or 'utf-8'):lower()
      local data_dir = vim.fn.stdpath('data')
      local path = vim.fs.joinpath(data_dir, 'site', 'spell', language .. '.' .. encoding .. '.add')
      paths[1] = absolute_path(path)
      -- The parent is created once by ensure_personal_watch_directories(),
      -- not here: path resolution also runs on each completion request.
    end
  end

  local unique, result = {}, {}
  for _, path in ipairs(paths) do
    if path:find('[\r\n\t]') then
      error('blink-cmp-nuspell: personal_dictionary paths cannot contain tabs or newlines')
    end
    if path:lower():match('%.spl$') then
      error('blink-cmp-nuspell: .spl files are compiled; use the corresponding text .add spellfile')
    end
    if not unique[path] then
      unique[path] = true
      result[#result + 1] = path
    end
  end
  return result
end

local function ensure_personal_watch_directories(paths)
  local seen = {}
  for _, path in ipairs(paths) do
    local directory = vim.fs.dirname(path)
    if directory and directory ~= '' and not seen[directory] then
      seen[directory] = true
      -- Needed when Neovim will create its default .add file on the first zg,
      -- and when a configured personal file lives in a not-yet-created folder.
      pcall(vim.fn.mkdir, directory, 'p')
    end
  end
end

function source:_close_personal_watchers()
  for _, watcher in ipairs(self.personal_watchers or {}) do
    if watcher.stop then pcall(watcher.stop, watcher) end
    close_handle(watcher)
  end
  self.personal_watchers = {}
  if self.personal_reload_timer then
    pcall(self.personal_reload_timer.stop, self.personal_reload_timer)
    close_handle(self.personal_reload_timer)
    self.personal_reload_timer = nil
  end
end

function source:_schedule_personal_reload()
  if self.closed or self.dead then return end
  if not self.personal_reload_timer then self.personal_reload_timer = uv.new_timer() end
  local timer = self.personal_reload_timer
  timer:stop()
  timer:start(120, 0, function()
    vim.schedule(function()
      if not self.closed then self:_send_personal_reload() end
    end)
  end)
end

function source:_watch_personal_paths(paths)
  self:_close_personal_watchers()
  if not uv.new_fs_event or #paths == 0 then return end

  local directories = {}
  for _, path in ipairs(paths) do
    local directory = vim.fs.dirname(path)
    directories[directory] = directories[directory] or {}
    directories[directory][vim.fs.basename(path)] = true
  end

  for directory, filenames in pairs(directories) do
    local watcher = uv.new_fs_event()
    if watcher then
      local ok = pcall(watcher.start, watcher, directory, {}, function(err, filename)
        if err then return end
        local basename = filename and vim.fs.basename(filename) or nil
        if not basename or filenames[basename] then self:_schedule_personal_reload() end
      end)
      if ok then
        self.personal_watchers[#self.personal_watchers + 1] = watcher
      else
        close_handle(watcher)
      end
    end
  end
end

function source:_write_personal_paths()
  if not self.ready or self.closed or self.dead then return end
  local payload = 'P'
  if #self.personal_paths > 0 then payload = payload .. '\t' .. table.concat(self.personal_paths, '\t') end
  self.stdin:write(payload .. '\n', function(err)
    if err then self:_fail('Could not update Nuspell personal dictionary paths: ' .. tostring(err)) end
  end)
end

function source:_refresh_personal_paths(ctx)
  local ok, paths = pcall(self._resolve_personal_paths, self, ctx)
  if not ok then
    notify('Could not resolve personal spellfiles: ' .. tostring(paths), vim.log.levels.WARN)
    return
  end

  local signature = table.concat(paths, '\0')
  if signature == self.personal_signature then return end
  self.personal_paths = paths
  self.personal_signature = signature
  ensure_personal_watch_directories(paths)
  self.cache = {}
  self.cache_order = {}
  self:_watch_personal_paths(paths)
  if self.ready then self:_write_personal_paths() end
end

function source:_send_personal_reload()
  if self.closed or self.dead then return end
  self.cache = {}
  self.cache_order = {}
  if not self.ready or not self.stdin or self.stdin:is_closing() then
    self.personal_reload_pending = true
    return
  end
  self.personal_reload_pending = false
  self.stdin:write('R\n', function(err)
    if err then self:_fail('Could not reload Nuspell personal dictionary: ' .. tostring(err)) end
  end)
end

function source.new(opts)
  local self = setmetatable({
    opts = copy_options(opts),
    pending = {},
    cache = {},
    cache_order = {},
    next_id = 0,
    ready = false,
    dead = false,
    closed = false,
    output_buffer = '',
    stderr_buffer = '',
    notified = false,
  }, source)

  active_sources[self] = true
  self.personal_paths = self:_resolve_personal_paths()
  ensure_personal_watch_directories(self.personal_paths)
  self.personal_signature = table.concat(self.personal_paths, '\0')
  self.started_personal_signature = self.personal_signature
  ensure_exit_autocmd()
  ensure_user_commands()
  self:_start()
  self:_watch_personal_paths(self.personal_paths)
  return self
end

function source:enabled()
  -- Deliberately independent of 'set spell': this source replaces the Vim
  -- spelling backend rather than relying on its window-local enable switch.
  return not self.closed and not self.dead
end

function source:_close_timer()
  if self.startup_timer then
    pcall(self.startup_timer.stop, self.startup_timer)
    close_handle(self.startup_timer)
    self.startup_timer = nil
  end
end

function source:_close_pipes()
  if self.stdout then
    pcall(self.stdout.read_stop, self.stdout)
    close_handle(self.stdout)
    self.stdout = nil
  end
  if self.stderr then
    pcall(self.stderr.read_stop, self.stderr)
    close_handle(self.stderr)
    self.stderr = nil
  end
  if self.stdin then
    close_handle(self.stdin)
    self.stdin = nil
  end
end

function source:_finish_pending_with_empty()
  local pending = self.pending
  self.pending = {}

  if self.closed then return end
  vim.schedule(function()
    for _, request in pairs(pending) do
      if not request.cancelled and not self.closed then
        pcall(empty_response, request.callback)
      end
    end
  end)
end

function source:_fail(message)
  if self.dead or self.closed then return end
  self.dead = true
  self.ready = false
  self:_close_timer()
  self:_finish_pending_with_empty()
  self:_close_pipes()

  if self.handle and not self.handle:is_closing() then
    pcall(self.handle.kill, self.handle, 'sigterm')
  end

  if message and message ~= '' and not self.notified then
    self.notified = true
    notify(message)
  end
end

function source:_cache_get(keyword)
  local value = self.cache[keyword]
  if value == nil then return nil end

  -- Tiny FIFO cache: no table scan or per-keystroke LRU bookkeeping.
  return vim.deepcopy(value)
end

function source:_cache_put(keyword, items)
  local capacity = self.opts.cache_size
  if capacity == 0 then return end

  if self.cache[keyword] == nil then
    self.cache_order[#self.cache_order + 1] = keyword
    if #self.cache_order > capacity then
      local oldest = table.remove(self.cache_order, 1)
      self.cache[oldest] = nil
    end
  end
  self.cache[keyword] = vim.deepcopy(items)
end

function source:_make_items(results, original)
  local items = {}
  local kind = require('blink.cmp.types').CompletionItemKind.Text
  local insert_format = vim.lsp.protocol.InsertTextFormat.PlainText
  local correction_index, completion_index = 0, 0

  for _, result in ipairs(results) do
    local is_correction = result.kind == 'S'
    local index
    if is_correction then
      correction_index = correction_index + 1
      index = correction_index
    else
      completion_index = completion_index + 1
      index = completion_index
    end

    items[#items + 1] = {
      label = result.word,
      insertText = result.word,
      insertTextFormat = insert_format,
      kind = kind,
      -- The worker already performed Unicode-aware matching. Reuse the query
      -- for both result classes so Blink does not discard equivalent matches
      -- such as Strass -> Straße during its later fuzzy-filtering stage.
      filterText = original,
      sortText = string.format('%d%04d', is_correction and 0 or 1, index),
      labelDetails = {
        description = is_correction and 'spelling'
          or (result.kind == 'P' and 'personal' or 'dictionary'),
      },
    }
  end

  return items
end

function source:_on_line(line)
  if line == 'RELOADED' then
    self.cache = {}
    self.cache_order = {}
    return
  end
  if line:sub(1, 15) == 'PERSONAL_ERROR\t' then
    notify(line:sub(16), vim.log.levels.WARN)
    return
  end
  if line == 'READY\t1' then
    self.ready = true
    self:_close_timer()
    if self.personal_signature ~= self.started_personal_signature then
      self:_write_personal_paths()
    end
    if self.personal_reload_pending then self:_send_personal_reload() end
    -- Requests made while Nuspell loads remain in `pending`. Cancelled
    -- requests are removed there, avoiding an unbounded stale-ID queue.
    for _, request in pairs(self.pending) do
      if not request.sent and not request.cancelled then self:_send(request) end
    end
    return
  end

  local id_text, result_kind, word = line:match('^(%d+)\t([SCP%.])\t(.*)$')
  if not id_text then return end

  local id = tonumber(id_text)
  local request = self.pending[id]
  if not request then return end

  if result_kind ~= '.' then
    if not request.cancelled then
      request.results[#request.results + 1] = { kind = result_kind, word = word }
    end
    return
  end

  self.pending[id] = nil
  if request.cancelled or self.closed then return end

  local items = self:_make_items(request.results, request.keyword)
  self:_cache_put(request.keyword, items)
  vim.schedule(function()
    if not request.cancelled and not self.closed then
      request.callback({
        items = vim.deepcopy(items),
        is_incomplete_forward = true,
        is_incomplete_backward = true,
      })
    end
  end)
end

function source:_start()
  local helper = self.opts.helper
  if type(helper) ~= 'string' or vim.fn.executable(helper) ~= 1 then
    self:_fail(
      'Nuspell helper not found: ' .. tostring(helper) .. '\n' ..
      'Build it from the plugin directory with: make'
    )
    return
  end

  self.stdin = uv.new_pipe(false)
  self.stdout = uv.new_pipe(false)
  self.stderr = uv.new_pipe(false)

  local args = {
    '--dictionary', self.opts.dictionary,
    '--max-completions', tostring(self.opts.max_completions),
    '--max-suggestions', tostring(self.opts.max_suggestions),
    '--cache-size', tostring(self.opts.cache_size),
    '--max-keyword-bytes', tostring(self.opts.max_keyword_bytes),
  }
  if self.opts.dictionary_aff then
    args[#args + 1] = '--aff'
    args[#args + 1] = self.opts.dictionary_aff
  end
  for _, path in ipairs(self.personal_paths) do
    args[#args + 1] = '--personal-dictionary'
    args[#args + 1] = path
  end
  for _, dir in ipairs(self.opts.dictionary_dirs) do
    args[#args + 1] = '--dictionary-dir'
    args[#args + 1] = dir
  end

  local process
  local handle, pid, spawn_error = uv.spawn(helper, {
    args = args,
    stdio = { self.stdin, self.stdout, self.stderr },
  }, function(code, signal)
    self.dead = true
    self.ready = false
    self.handle = nil
    self:_close_timer()
    self:_close_pipes()

    if not self.closed then
      self:_finish_pending_with_empty()
      local detail = self.stderr_buffer:gsub('%s+$', '')
      if detail == '' and code ~= 0 then
        detail = ('Nuspell worker exited with code %d (signal %d).'):format(code, signal)
      end
      if detail ~= '' and not self.notified then
        self.notified = true
        notify(detail)
      end
    end

    close_handle(process)
  end)

  if not handle then
    self:_close_pipes()
    self:_fail('Could not start Nuspell worker: ' .. tostring(spawn_error))
    return
  end

  process = handle
  self.handle = handle
  self.pid = pid
  self.startup_timer = uv.new_timer()
  self.startup_timer:start(self.opts.startup_timeout_ms, 0, function()
    if not self.ready and not self.closed then
      self:_fail(('Nuspell worker did not finish loading within %d ms.'):format(
        self.opts.startup_timeout_ms
      ))
    end
  end)

  self.stdout:read_start(function(err, data)
    if err then
      self:_fail('Nuspell worker stdout error: ' .. tostring(err))
      return
    end
    if not data then return end

    self.output_buffer = self.output_buffer .. data
    if #self.output_buffer > MAX_OUTPUT_BUFFER then
      self:_fail('Nuspell worker produced an oversized response.')
      return
    end

    while true do
      local newline = self.output_buffer:find('\n', 1, true)
      if not newline then break end
      local line = self.output_buffer:sub(1, newline - 1)
      self.output_buffer = self.output_buffer:sub(newline + 1)
      self:_on_line(line)
    end
  end)

  self.stderr:read_start(function(err, data)
    if err or not data then return end
    if #self.stderr_buffer < MAX_STDERR_BUFFER then
      local remaining = MAX_STDERR_BUFFER - #self.stderr_buffer
      self.stderr_buffer = self.stderr_buffer .. data:sub(1, remaining)
    end
  end)
end

function source:get_completions(ctx, callback)
  if self.closed or self.dead then
    empty_response(callback)
    return function() end
  end

  local ok, enabled = pcall(self.opts.enable_in_context, ctx)
  if not ok then
    notify('enable_in_context failed: ' .. tostring(enabled), vim.log.levels.WARN)
    empty_response(callback)
    return function() end
  end
  if not enabled then
    empty_response(callback)
    return function() end
  end

  self:_refresh_personal_paths(ctx)
  local keyword = get_keyword(ctx)
  local char_count = vim.fn.strchars(keyword)
  if keyword == '' or char_count < self.opts.min_keyword_length or
      #keyword > self.opts.max_keyword_bytes or keyword:find('[%s%z]') then
    empty_response(callback)
    return function() end
  end

  local cached = self:_cache_get(keyword)
  if cached then
    local cancelled = false
    vim.schedule(function()
      if not cancelled and not self.closed then
        callback({
          items = cached,
          is_incomplete_forward = true,
          is_incomplete_backward = true,
        })
      end
    end)
    return function() cancelled = true end
  end

  if not self.ready then
    if self.dead then
      empty_response(callback)
      return function() end
    end
  end

  self.next_id = self.next_id + 1
  local id = self.next_id
  local request = {
    id = id,
    keyword = keyword,
    callback = callback,
    results = {},
    cancelled = false,
    sent = false,
  }
  self.pending[id] = request

  if self.ready then self:_send(request) end

  return function()
    request.cancelled = true
    -- Nuspell calls cannot be interrupted mid-request, but removing the ID
    -- makes the eventual worker response a cheap no-op.
    self.pending[id] = nil
  end
end

function source:_send(request)
  if request.cancelled then
    self.pending[request.id] = nil
    return
  end
  if not self.stdin or self.stdin:is_closing() then
    self:_fail('Nuspell worker stdin is unavailable.')
    return
  end

  request.sent = true
  local payload = tostring(request.id) .. '\t' .. request.keyword .. '\n'
  self.stdin:write(payload, function(err)
    if err then self:_fail('Could not write to Nuspell worker: ' .. tostring(err)) end
  end)
end

function source:close(silent)
  if self.closed then return end
  self.closed = true
  self.dead = true
  active_sources[self] = nil

  self.pending = {}
  self:_close_timer()
  self:_close_personal_watchers()
  self.cache = {}
  self.cache_order = {}
  self:_close_pipes()

  if self.handle and not self.handle:is_closing() then
    pcall(self.handle.kill, self.handle, 'sigterm')
  end

  -- Both explicit cleanup and VimLeavePre cleanup are intentionally quiet.
end

return source
