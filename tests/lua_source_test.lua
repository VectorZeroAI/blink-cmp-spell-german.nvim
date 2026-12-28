-- Lightweight integration test for the Lua Blink source. The vim/libuv surface
-- is stubbed so this can run under LuaJIT, Lua 5.4, or texlua without Neovim.

local root = assert(arg[1], 'plugin root argument required')
package.path = root .. '/lua/?.lua;' .. root .. '/lua/?/init.lua;' .. package.path

local scheduled = {}
local writes = {}
local fs_events = {}
local mkdir_calls = 0
local stdout

local function deepcopy(value)
  if type(value) ~= 'table' then return value end
  local copy = {}
  for key, item in pairs(value) do copy[key] = deepcopy(item) end
  return copy
end

local function pipe()
  return {
    closed = false,
    read_start = function(self, callback)
      self.read_callback = callback
      if self.initial_data then
        local data = self.initial_data
        self.initial_data = nil
        callback(nil, data)
      end
    end,
    read_stop = function() end,
    is_closing = function(self) return self.closed end,
    close = function(self) self.closed = true end,
    write = function(_, payload, callback)
      writes[#writes + 1] = payload
      if payload == 'R\n' then
        stdout.read_callback(nil, 'RELOADED\n')
      else
        local id, keyword = payload:match('^(%d+)\t([^\n]+)\n$')
        local response = {}
        if keyword == 'Strasse' then
          response[#response + 1] = id .. '\tS\tStraße\n'
        elseif keyword == 'Hau' then
          response[#response + 1] = id .. '\tC\tHaus\n'
          response[#response + 1] = id .. '\tC\tHausboot\n'
        end
        response[#response + 1] = id .. '\t.\t\n'
        stdout.read_callback(nil, table.concat(response))
      end
      if callback then callback(nil) end
    end,
  }
end

local process = {
  closed = false,
  is_closing = function(self) return self.closed end,
  close = function(self) self.closed = true end,
  kill = function(self) self.killed = true end,
}

vim = {
  uv = {
    new_fs_event = function()
      local event = {
        closed = false,
        start = function(self, path, _, callback)
          self.path, self.callback = path, callback
        end,
        stop = function(self) self.stopped = true end,
        is_closing = function(self) return self.closed end,
        close = function(self) self.closed = true end,
      }
      fs_events[#fs_events + 1] = event
      return event
    end,
    new_timer = function()
      return {
        closed = false,
        start = function(self, timeout, repeat_ms, callback)
          self.timeout, self.repeat_ms, self.callback = timeout, repeat_ms, callback
        end,
        stop = function(self) self.stopped = true end,
        is_closing = function(self) return self.closed end,
        close = function(self) self.closed = true end,
      }
    end,
    new_pipe = function()
      local result = pipe()
      return result
    end,
    spawn = function(_, config, on_exit)
      -- Capture stdout and make the worker report readiness when read_start is
      -- called. Stdio order is stdin, stdout, stderr.
      stdout = config.stdio[2]
      stdout.initial_data = 'READY\t1\n'
      process.on_exit = on_exit
      return process, 1234, nil
    end,
  },
  fs = {
    dirname = function(path) return path:match('^(.*)/[^/]+$') or '.' end,
    basename = function(path) return path:match('([^/]+)$') or path end,
    joinpath = function(...) return table.concat({ ... }, '/') end,
  },
  fn = {
    expand = function(path) return path end,
    executable = function() return 1 end,
    strchars = function(value) return #value end,
    stdpath = function() return '/mock/data' end,
    fnamemodify = function(path) return path end,
    mkdir = function() mkdir_calls = mkdir_calls + 1; return 1 end,
  },
  o = { encoding = 'utf-8' },
  api = {
    nvim_create_augroup = function() return 1 end,
    nvim_create_autocmd = function() end,
    nvim_get_current_buf = function() return 1 end,
    nvim_get_option_value = function(name)
      if name == 'spelllang' or name == 'spellfile' then return '' end
      return nil
    end,
    nvim_create_user_command = function(name, callback)
      _G.user_commands = _G.user_commands or {}
      _G.user_commands[name] = callback
    end,
    nvim_cmd = function(command)
      assert(command.cmd == 'spellgood', 'NuspellAddWord should use Neovim spellgood')
    end,
  },
  lsp = { protocol = { InsertTextFormat = { PlainText = 1 } } },
  log = { levels = { ERROR = 1, WARN = 2 } },
  schedule = function(callback) scheduled[#scheduled + 1] = callback end,
  notify = function() end,
  notify_once = function() end,
  deepcopy = deepcopy,
}

package.preload['blink.cmp.types'] = function()
  return { CompletionItemKind = { Text = 1 } }
end

local function flush()
  while #scheduled > 0 do
    local callbacks = scheduled
    scheduled = {}
    for _, callback in ipairs(callbacks) do callback() end
  end
end

local module = require('blink-cmp-nuspell')
local ok = pcall(module.new, false)
assert(not ok, 'non-table opts should be rejected')

local spl_ok, spl_error = pcall(module.new, {
  helper = '/mock/blink-cmp-nuspell',
  personal_dictionary = '/mock/de.utf-8.add.spl',
})
assert(not spl_ok and tostring(spl_error):find('compiled', 1, true),
  'compiled .spl files should be rejected with guidance to use the editable .add file')

local source = module.new({
  helper = '/mock/blink-cmp-nuspell',
  min_keyword_length = 1,
  max_completions = 8,
  max_suggestions = 8,
})

local typo_result
local typo_context = { marker = 'method-self' }
typo_context.get_keyword = function(self)
  assert(self.marker == 'method-self', 'Blink context method must receive self')
  return 'Strasse'
end
local cancel = source:get_completions(typo_context, function(result)
  typo_result = result.items
end)
assert(type(cancel) == 'function', 'source must return a cancellation function')
flush()
assert(source.startup_timer == nil, 'startup timer must stop after worker readiness')
assert(#fs_events == 1, 'source should watch the default Neovim spellfile directory')
local initial_mkdir_calls = mkdir_calls
assert(#typo_result == 1 and typo_result[1].label == 'Straße', 'correction should be returned')
assert(typo_result[1].filterText == 'Strasse', 'correction must survive Blink fuzzy filtering')
assert(typo_result[1].labelDetails.description == 'spelling', 'correction should be marked as spelling')

local write_count = #writes
local cached_result
source:get_completions({ get_keyword = function() return 'Strasse' end }, function(result)
  cached_result = result.items
end)
flush()
assert(#writes == write_count, 'Lua cache should avoid another IPC request')
assert(mkdir_calls == initial_mkdir_calls, 'completion lookups must not perform repeated directory creation')
assert(cached_result[1].label == 'Straße', 'cached result should be preserved')

local cancelled_callback_called = false
local cancel_pending = source:get_completions({ get_keyword = function() return 'Hau' end }, function()
  cancelled_callback_called = true
end)
cancel_pending()
flush()
assert(not cancelled_callback_called, 'cancelled callback must not be delivered')

local prefix_result
source:get_completions({ get_keyword = function() return 'Hau' end }, function(result)
  prefix_result = result.items
end)
flush()
assert(#prefix_result == 2, 'dictionary prefix completions should be returned')
assert(prefix_result[1].label == 'Haus' and prefix_result[2].label == 'Hausboot')
assert(prefix_result[1].labelDetails.description == 'dictionary')

assert(user_commands.NuspellAddWord, 'NuspellAddWord command should be registered')
local before_add = #writes
user_commands.NuspellAddWord({ args = 'Yar' })
flush()
assert(#writes == before_add + 1 and writes[#writes] == 'R\n',
  'NuspellAddWord should reload the persistent personal dictionary')

-- A Neovim :zg write is picked up by the directory watcher without a restart.
fs_events[1].callback(nil, 'de.utf-8.add')
assert(source.personal_reload_timer and source.personal_reload_timer.callback,
  'personal file event should schedule a debounced reload')
source.personal_reload_timer.callback()
flush()
assert(writes[#writes] == 'R\n', 'filesystem changes should reload the personal dictionary')

source:close(true)
assert(source.closed and source.dead, 'close should terminate source lifecycle')
print('Lua source tests passed')
