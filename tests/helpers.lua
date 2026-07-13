-- Shared harness for the headless UI specs (tests/*.lua, run via tests/run.sh).
-- Each spec does:
--   local t = dofile('tests/helpers.lua')
--   t.check('name', ok_boolean, 'optional detail')
--   t.note('name', 'detail')   -- informational, never counts as a failure
--   t.finish()                 -- writes results to $BASELINE_TEST_OUT and quits
-- Specs run inside a full nvim session (the real init.lua), so they exercise
-- the actual startup layout; run.sh boots them at 220x50 because the 80x24
-- headless default genuinely cannot fit the layout (panels start collapsed).

local M = { results = {} }

function M.check(name, ok, detail)
  M.results[#M.results + 1] =
    string.format('%s %s%s', ok and 'PASS' or 'FAIL', name, detail and (' -- ' .. tostring(detail)) or '')
end

function M.note(name, detail)
  M.results[#M.results + 1] = string.format('INFO %s%s', name, detail and (' -- ' .. tostring(detail)) or '')
end

function M.finish()
  local path = vim.env.BASELINE_TEST_OUT
  if path then
    local f = io.open(path, 'w')
    if f then
      f:write(table.concat(M.results, '\n') .. '\n')
      f:close()
    end
  else
    for _, r in ipairs(M.results) do
      print(r)
    end
  end
  vim.cmd('qa!')
end

return M
