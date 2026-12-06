local nio = require("nio")
local async = require("neotest.async")
local FanoutAccum = require("neotest.types").FanoutAccum
local logger = require("neotest.logging")

local DotNetUtils = {}

--- Cache of completed `dotnet test -t` results, keyed by project path.
--- Each entry is { result_code = number|nil, output = string[]|string }.
--- Results are kept persistently so concurrent discovery waves reuse them
--- instead of re-running `dotnet test -t` (and MSBuild) for every wave.
local completed_cache = {}
--- Futures for in-flight `dotnet test -t` runs, keyed by project path.
--- Used to deduplicate concurrent discovery waves for the same project.
local in_flight_cache = {}

--- Clear the cached test full names for a project (or all projects if nil).
--- Call this when source files change so the cache is refreshed.
function DotNetUtils.clear_test_full_names_cache(project_path)
  if project_path then
    completed_cache[project_path] = nil
    in_flight_cache[project_path] = nil
  else
    completed_cache = {}
    in_flight_cache = {}
  end
end

function DotNetUtils.get_test_full_names(project_path)
  -- 1. Return the completed result immediately if already cached.
  if completed_cache[project_path] then
    local cached = completed_cache[project_path]
    return {
      is_complete = function()
        return true
      end,
      result = function()
        return cached
      end,
    }
  end

  -- 2. Deduplicate concurrent discovery waves for the same project.
  if in_flight_cache[project_path] then
    local fut = in_flight_cache[project_path]
    return {
      is_complete = function()
        return fut.is_set()
      end,
      result = function()
        fut.wait()
        return completed_cache[project_path]
      end,
    }
  end

  -- 3. No cache hit: run `dotnet test -t`.
  local fut = async.control.future()
  in_flight_cache[project_path] = fut

  local finish_future = async.control.future()
  local stream_path = vim.fn.tempname()
  local result_code

  logger.debug("neotest-dotnet: Running dotnet test for " .. project_path .. " as no cache found.")

  local data_accum = FanoutAccum(function(prev, new)
    if not prev then
      return new
    end
    return prev .. new
  end, nil)

  local open_err, stream_fd = async.uv.fs_open(stream_path, "w", 438)
  assert(not open_err, open_err)

  data_accum:subscribe(function(data)
    vim.uv.fs_write(stream_fd, data, nil, function(write_err)
      assert(not write_err, write_err)
    end)
  end)

  local test_names_started = false

  local test_command = "dotnet test -t " .. project_path .. " -- NUnit.DisplayName=FullName"
  local success, job = pcall(nio.fn.jobstart, test_command, {
    pty = true,
    on_stdout = function(_, data)
      for _, line in ipairs(data) do
        if test_names_started then
          -- Trim leading and trailing whitespace before writing
          line = line:gsub("^%s*(.-)%s*$", "%1")
          nio.run(function()
            data_accum:push(line .. "\n")
          end)
        end
        if line:find("The following Tests are available") then
          test_names_started = true
        end
      end
    end,
    on_exit = function(_, code)
      result_code = code
      finish_future.set()
    end,
  })

  if not success then
    local write_err, _ = nio.uv.fs_write(stream_fd, job)
    assert(not write_err, write_err)
    result_code = 1
    finish_future.set()
  end

  return {
    is_complete = function()
      return result_code ~= nil
    end,
    result = function()
      finish_future:wait()
      local close_err = nio.uv.fs_close(stream_fd)
      assert(not close_err, close_err)
      pcall(nio.fn.chanclose, job)
      local output = nio.fn.readfile(stream_path)

      logger.debug("DotNetUtils.get_test_full_names output: ")
      logger.debug(output)

      local result = {
        result_code = result_code,
        output = output,
      }

      -- Cache the completed result persistently and signal any waiters.
      completed_cache[project_path] = result
      in_flight_cache[project_path] = nil
      fut.set()

      return result
    end,
  }
end

return DotNetUtils
