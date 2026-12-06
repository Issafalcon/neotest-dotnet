local lib = require("neotest.lib")
local logger = require("neotest.logging")
local FrameworkDiscovery = require("neotest-dotnet.framework-discovery")
local build_spec_utils = require("neotest-dotnet.utils.build-spec-utils")
local Tree = require("neotest.types").Tree

local DotnetNeotestAdapter = { name = "neotest-dotnet" }
local dap = { adapter_name = "netcoredbg" }
local custom_attribute_args
local dotnet_additional_args
local discovery_root = "project"

DotnetNeotestAdapter.root = function(path)
  if discovery_root == "solution" then
    return lib.files.match_root_pattern("*.sln")(path)
  else
    return lib.files.match_root_pattern("*.csproj", "*.fsproj")(path)
  end
end

DotnetNeotestAdapter.is_test_file = function(file_path)
  if not (vim.endswith(file_path, ".cs") or vim.endswith(file_path, ".fs")) then
    return false
  end
  local ok, content = pcall(lib.files.read, file_path)
  if not ok or not content then
    return true
  end
  -- Strip comments so attributes inside commented-out code do not trigger
  -- detection (which would create empty nodes that fail parent dirs).
  local stripped = content:gsub("/%*.-%*/", ""):gsub("//[^\r\n]*", "")

  local found_derived_attribute
  local found_standard_test_attribute

  -- Combine all attribute list arrays into one
  local all_attributes = FrameworkDiscovery.all_test_attributes

  for _, test_attribute in ipairs(all_attributes) do
    if stripped:find("%[" .. test_attribute) then
      found_standard_test_attribute = true
      break
    end
  end

  if custom_attribute_args then
    for _, framework_attrs in pairs(custom_attribute_args) do
      for _, value in ipairs(framework_attrs) do
        if stripped:find("%[" .. value) then
          found_derived_attribute = true
          break
        end
      end
    end
  end

  return found_standard_test_attribute or found_derived_attribute
end

DotnetNeotestAdapter.filter_dir = function(name)
  return name ~= "bin" and name ~= "obj"
end

DotnetNeotestAdapter._build_position = function(...)
  local args = { ... }

  logger.debug("neotest-dotnet: Buil Position Args: ")
  logger.debug(args)

  local framework =
    FrameworkDiscovery.get_test_framework_utils_from_source(args[2], custom_attribute_args) -- args[2] is the content of the file

  logger.debug("neotest-dotnet: Framework: ")
  logger.debug(framework)

  return framework.build_position(...)
end

DotnetNeotestAdapter._position_id = function(...)
  local args = { ... }
  local framework = args[1].framework and require("neotest-dotnet." .. args[1].framework)
    or require("neotest-dotnet.xunit")
  return framework.position_id(...)
end

---@param path any The path to the file to discover positions in
---@return neotest.Tree
DotnetNeotestAdapter.discover_positions = function(path)
  local content = lib.files.read(path)
  local test_framework =
    FrameworkDiscovery.get_test_framework_utils_from_source(content, custom_attribute_args)
  local framework_queries = test_framework.get_treesitter_queries(custom_attribute_args)

  local query = [[
    ;; --Namespaces
    ;; Matches namespace with a '.' in the name
    (namespace_declaration
        name: (qualified_name) @namespace.name
    ) @namespace.definition

    ;; Matches namespace with a single identifier (no '.')
    (namespace_declaration
        name: (identifier) @namespace.name
    ) @namespace.definition

    ;; Matches file-scoped namespaces (qualified and unqualified respectively)
    (file_scoped_namespace_declaration
        name: (qualified_name) @namespace.name
    ) @namespace.definition

    (file_scoped_namespace_declaration
        name: (identifier) @namespace.name
    ) @namespace.definition
  ]] .. framework_queries

  local tree = lib.treesitter.parse_positions(path, query, {
    nested_namespaces = true,
    nested_tests = true,
    build_position = "require('neotest-dotnet')._build_position",
    position_id = "require('neotest-dotnet')._position_id",
  })

  logger.debug("neotest-dotnet: Original Position Tree: ")
  logger.debug(tree:to_list())

  local modified_tree = test_framework.post_process_tree_list(tree, path)

  logger.debug("neotest-dotnet: Post-processed Position Tree: ")
  logger.debug(modified_tree:to_list())

  -- Preserve C# file-scoped namespaces (`namespace Foo.Bar;`), whose Treesitter
  -- range ends on the declaration line so neotest drops them. Wrap the test
  -- nodes under a synthetic namespace node so their IDs stay stable.
  local ok, file_content = pcall(lib.files.read, path)
  if ok and file_content then
    local ns_name
    for line in file_content:gmatch("[^\r\n]+") do
      local matched = line:match("^%s*namespace%s+([%w_%.]+)%s*;")
      if matched then
        ns_name = matched
        break
      end
    end

    if ns_name then
      local tree_list = modified_tree:to_list()
      local first_child = tree_list[2]
      if first_child and type(first_child) == "table" and first_child[1] and first_child[1].is_class then
        local file_pos = tree_list[1]

        local function prefix_ns(id, p, ns)
          if not id or not vim.startswith(id, p .. "::") then
            return id
          end
          local dotted_prefix = p .. "::" .. ns .. "::"
          local colon_prefix = p .. "::" .. ns:gsub("%.", "::") .. "::"
          if vim.startswith(id, dotted_prefix) or vim.startswith(id, colon_prefix) then
            return id
          end
          return p .. "::" .. ns .. id:sub(#p + 1)
        end

        local function rewrite_tree_ids(list, p, ns)
          for i, item in ipairs(list) do
            if i == 1 and type(item) == "table" and item.id then
              item.id = prefix_ns(item.id, p, ns)
              if item.running_id then
                item.running_id = prefix_ns(item.running_id, p, ns)
              end
            elseif type(item) == "table" then
              rewrite_tree_ids(item, p, ns)
            end
          end
        end

        local ns_pos = {
          type = "namespace",
          framework = first_child[1].framework or "xunit",
          is_class = false,
          name = ns_name,
          path = path,
          id = path .. "::" .. ns_name,
          range = file_pos.range,
        }
        local ns_subtree = { ns_pos }
        for i = 2, #tree_list do
          rewrite_tree_ids(tree_list[i], path, ns_name)
          table.insert(ns_subtree, tree_list[i])
        end
        return Tree.from_list({ file_pos, ns_subtree }, function(pos)
          return pos.id
        end)
      end
    end
  end

  return modified_tree
end

---@summary Neotest core interface method: Build specs for running tests
---@param args neotest.RunArgs
---@return nil | neotest.RunSpec | neotest.RunSpec[]
DotnetNeotestAdapter.build_spec = function(args)
  logger.debug("neotest-dotnet: Creating specs from Tree (as list): ")
  logger.debug(args.tree:to_list())

  local additional_args = args.dotnet_additional_args or dotnet_additional_args or nil

  local specs = build_spec_utils.create_specs(args.tree, nil, additional_args)

  logger.debug("neotest-dotnet: Created " .. #specs .. " specs, with contents: ")
  logger.debug(specs)

  if args.strategy == "dap" then
    if #specs > 1 then
      logger.warn(
        "neotest-dotnet: DAP strategy does not support multiple test projects. Please debug test projects or individual tests. Falling back to using default strategy."
      )
      args.strategy = "integrated"
      return specs
    else
      specs[1].dap = dap
      specs[1].strategy = require("neotest-dotnet.strategies.netcoredbg")
    end
  end

  return specs
end

---@async
---@param spec neotest.RunSpec
---@param _ neotest.StrategyResult
---@param tree neotest.Tree
---@return neotest.Result[]
DotnetNeotestAdapter.results = function(spec, _, tree)
  local output_file = spec.context.results_path

  logger.debug("neotest-dotnet: Fetching results from neotest tree (as list): ")
  logger.debug(tree:to_list())

  local test_framework = FrameworkDiscovery.get_test_framework_utils_from_tree(tree)

  -- xUnit: match TRX results by fully qualified name rather than substring on
  -- the short method name, which breaks when a test is named e.g. `Test`.
  if test_framework == require("neotest-dotnet.xunit") then
    local TrxUtils = require("neotest-dotnet.utils.trx-utils")
    local NodeTreeUtils = require("neotest-dotnet.utils.neotest-node-tree-utils")

    local function as_list(val)
      if not val then
        return {}
      end
      if val[1] ~= nil then
        return val
      end
      return { val }
    end

    local parsed_data = TrxUtils.parse_trx(output_file)
    local test_results_node = parsed_data.TestRun and parsed_data.TestRun.Results
    local test_defs_node = parsed_data.TestRun and parsed_data.TestRun.TestDefinitions

    if not test_results_node or not test_results_node.UnitTestResult then
      local run_outcome = {}
      run_outcome[spec.context.id] = { status = "failed" }
      return run_outcome
    end

    local test_results = as_list(test_results_node.UnitTestResult)
    local test_defs = as_list(test_defs_node and test_defs_node.UnitTest)
    local td_by_id = {}
    for _, def in ipairs(test_defs) do
      if def._attr and def._attr.id then
        td_by_id[def._attr.id] = def
      end
    end

    local test_nodes = NodeTreeUtils.get_test_nodes_data(tree)
    local by_fqn_raw = {}
    local by_fqn_base = {}
    local by_display_name = {}
    for _, node in ipairs(test_nodes) do
      local nd = node:data()
      local _, ext_end = nd.id:find("%.[cf]s::")
      if ext_end then
        local fqn_raw = nd.id:sub(ext_end + 1):gsub("::", ".")
        local fqn_base = fqn_raw:gsub("%(.*$", "")
        by_fqn_raw[fqn_raw] = nd
        by_fqn_base[fqn_base] = by_fqn_base[fqn_base] or {}
        table.insert(by_fqn_base[fqn_base], nd)
      end
      if nd.display_name then
        by_display_name[nd.display_name] = nd
      end
    end

    local outcome_mapper = {
      Passed = "passed",
      Failed = "failed",
      Skipped = "skipped",
      NotExecuted = "skipped",
    }

    local neotest_results = {}
    for _, value in ipairs(test_results) do
      if value._attr and value._attr.testName then
        local qualified_test_name
        local def = value._attr.testId and td_by_id[value._attr.testId]
        if def and def._attr and def._attr.name then
          local dot_index = def._attr.name:find("%.")
          local bracket_index = def._attr.name:find("%(")
          if dot_index ~= nil and (bracket_index == nil or dot_index < bracket_index) then
            qualified_test_name = def._attr.name
          elseif def.TestMethod and def.TestMethod._attr then
            if bracket_index == nil then
              qualified_test_name = def.TestMethod._attr.className .. "." .. def.TestMethod._attr.name
            else
              qualified_test_name = def.TestMethod._attr.className .. "." .. def._attr.name
            end
          end
        end

        local test_name = value._attr.testName
        local base_qn = qualified_test_name and qualified_test_name:gsub("%(.*$", "")
        local base_tn = test_name:gsub("%(.*$", "")

        local matched_list
        local exact = (qualified_test_name and by_fqn_raw[qualified_test_name])
          or by_fqn_raw[test_name]
          or by_display_name[test_name]
        if exact then
          matched_list = { exact }
        else
          matched_list = (base_qn and by_fqn_base[base_qn]) or by_fqn_base[base_tn]
        end

        if matched_list then
          local outcome = outcome_mapper[value._attr.outcome] or "failed"
          local error_info
          if value.Output and value.Output.ErrorInfo and outcome == "failed" then
            local stack_trace = value.Output.ErrorInfo.StackTrace or ""
            error_info = (value.Output.ErrorInfo.Message or "") .. "\n" .. stack_trace
          end

          for _, node_data in ipairs(matched_list) do
            neotest_results[node_data.id] = neotest_results[node_data.id]
              or {
                status = outcome,
                short = (node_data.full_name or node_data.name) .. ":" .. outcome,
                errors = {},
              }

            if outcome == "failed" then
              neotest_results[node_data.id].status = "failed"
              neotest_results[node_data.id].short = (node_data.full_name or node_data.name) .. ":failed"
            end
            if error_info then
              table.insert(neotest_results[node_data.id].errors, {
                message = test_name .. ": " .. error_info,
              })
              neotest_results[node_data.id].status = "failed"
            end
          end
        end
      end
    end

    return neotest_results
  end

  local results = test_framework.generate_test_results(output_file, tree, spec.context.id)
  return results
end

setmetatable(DotnetNeotestAdapter, {
  __call = function(_, opts)
    if type(opts.dap) == "table" then
      for k, v in pairs(opts.dap) do
        dap[k] = v
      end
    end
    if type(opts.custom_attributes) == "table" then
      custom_attribute_args = opts.custom_attributes
    end
    if type(opts.dotnet_additional_args) == "table" then
      dotnet_additional_args = opts.dotnet_additional_args
    end
    if type(opts.discovery_root) == "string" then
      discovery_root = opts.discovery_root
    end

    local function find_runsettings_files()
      local files = {}
      for _, runsettingsFile in
        ipairs(vim.fn.glob(vim.fn.getcwd() .. "**/*.runsettings", false, true))
      do
        table.insert(files, runsettingsFile)
      end

      for _, runsettingsFile in
        ipairs(vim.fn.glob(vim.fn.getcwd() .. "**/.runsettings", false, true))
      do
        table.insert(files, runsettingsFile)
      end

      return files
    end

    local function select_runsettings_file()
      local files = find_runsettings_files()
      if #files == 0 then
        print("No .runsettings files found")
        vim.g.neotest_dotnet_runsettings_path = nil
        return
      end

      vim.ui.select(files, {
        prompt = "Select runsettings file:",
        format_item = function(item)
          return vim.fn.fnamemodify(item, ":p:.")
        end,
      }, function(choice)
        if choice then
          vim.g.neotest_dotnet_runsettings_path = choice
          print("Selected runsettings file: " .. choice)
        end
      end)
    end

    vim.api.nvim_create_user_command("NeotestSelectRunsettingsFile", select_runsettings_file, {})
    vim.api.nvim_create_user_command("NeotestClearRunsettings", function()
      vim.g.neotest_dotnet_runsettings_path = nil
    end, {})
    return DotnetNeotestAdapter
  end,
})

return DotnetNeotestAdapter
