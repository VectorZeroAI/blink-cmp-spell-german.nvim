-- Run with:
--   PLUGIN_ROOT=/path/to/blink-cmp-nuspell nvim --headless -u NONE -l scripts/benchmark.lua
-- The Lua benchmark requires blink.cmp to be on runtimepath because the source
-- uses its CompletionItemKind enum. Set BLINK_CMP_NUSPELL_HELPER if needed.

local root = assert(vim.env.PLUGIN_ROOT, 'PLUGIN_ROOT must point to the plugin checkout')
local dictionary = vim.env.NUSPELL_DICTIONARY or 'de_DE'
local word = vim.env.BENCHMARK_WORD or 'Strasse'
local repetitions = tonumber(vim.env.BENCHMARK_REPETITIONS or '50')
local max_suggestions = tonumber(vim.env.BENCHMARK_MAX_SUGGESTIONS or '8')

vim.opt.spell = true
vim.opt.spelllang = { vim.env.VIM_SPELLLANG or 'de' }

package.path = root .. '/lua/?.lua;' .. root .. '/lua/?/init.lua;' .. package.path

local source = require('blink-cmp-nuspell').new({
  dictionary = dictionary,
  dictionary_aff = vim.env.NUSPELL_DICTIONARY_AFF,
  helper = vim.env.BLINK_CMP_NUSPELL_HELPER,
  cache_size = 0,
  max_completions = 0,
  max_suggestions = max_suggestions,
  min_keyword_length = 1,
})

local uv = vim.uv or vim.loop
local context = { get_keyword = function() return word end }

local function wait_for_ready()
  local ready = false
  source:get_completions(context, function()
    ready = true
  end)
  assert(vim.wait(15000, function() return ready end, 5), 'Nuspell worker did not become ready')
end

local function median(values)
  local sorted = vim.deepcopy(values)
  table.sort(sorted)
  local n = #sorted
  if n % 2 == 1 then return sorted[(n + 1) / 2] end
  return (sorted[n / 2] + sorted[n / 2 + 1]) / 2
end

local function percentile(values, p)
  local sorted = vim.deepcopy(values)
  table.sort(sorted)
  return sorted[math.max(1, math.ceil(#sorted * p))]
end

local function stats(name, values)
  local sum = 0
  local minimum = math.huge
  local maximum = 0
  for _, value in ipairs(values) do
    sum = sum + value
    minimum = math.min(minimum, value)
    maximum = math.max(maximum, value)
  end
  print(('%-24s median %8.3f ms | p95 %8.3f ms | min %8.3f ms | mean %8.3f ms | max %8.3f ms'):
    format(name, median(values), percentile(values, 0.95), minimum, sum / #values, maximum))
end

local function measure_worker(count)
  local samples = {}
  for i = 1, count do
    local done = false
    local started = uv.hrtime()
    source:get_completions(context, function()
      samples[i] = (uv.hrtime() - started) / 1e6
      done = true
    end)
    assert(vim.wait(15000, function() return done end, 1), 'timed out waiting for Nuspell response')
  end
  return samples
end

local function measure_vim(count)
  local samples = {}
  for i = 1, count do
    local started = uv.hrtime()
    local ok, result = pcall(vim.fn.spellsuggest, word, max_suggestions, 0)
    if not ok then error('vim.fn.spellsuggest failed: ' .. tostring(result)) end
    samples[i] = (uv.hrtime() - started) / 1e6
  end
  return samples
end

local ok, err = xpcall(function()
  print(('Benchmark word: %s | repetitions: %d | spelllang: %s'):format(
    word, repetitions, vim.o.spelllang
  ))
  wait_for_ready() -- excludes worker startup from steady-state measurements
  measure_worker(5) -- warm up Nuspell and process/pipe paths
  measure_vim(5) -- warm up Vim's spell subsystem

  local worker = measure_worker(repetitions)
  local native = measure_vim(repetitions)

  print('')
  stats('Nuspell worker (IPC)', worker)
  stats('vim.fn.spellsuggest()', native)
  print('')
  print('Note: cache is disabled for both benchmark runs. Worker timings include IPC and callback delivery.')
  print('Note: verify that Vim has the requested spell dictionary installed; otherwise its result may be empty.')
end, debug.traceback)

source:close(true)
if not ok then
  io.stderr:write(err .. '\n')
  vim.cmd('cquit 1')
else
  vim.cmd('qa!')
end
