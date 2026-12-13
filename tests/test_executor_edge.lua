local MiniTest = require("mini.test")
local expect = MiniTest.expect
local H = require("tests.helpers")

local node_mod = require("sap.tree.node")
local scanner = require("sap.tree.scanner")
local render = require("sap.buffer.render")
local diff = require("sap.buffer.diff")
local executor = require("sap.fs.executor")

local T = MiniTest.new_set()

local function build_snapshot(dir, expand_subdirs)
	local real = (vim.uv or vim.loop).fs_realpath(dir) or dir
	local tree = node_mod.new(real)
	tree:set_children(tree.root, scanner.scan_dir_sync(real))
	for _, sub in ipairs(expand_subdirs or {}) do
		local node = tree.by_path[real .. "/" .. sub]
		if node then
			node.expanded = true
			tree:set_children(node, scanner.scan_dir_sync(node.path))
		end
	end
	local rows = tree:visible_rows({ show_hidden = true })
	local visible_ids = {}
	local lines = {}
	for i, r in ipairs(rows) do
		visible_ids[r.node.id] = true
		lines[i] = render.format_line(r, 2)
	end
	local snapshot = {
		root_path = real,
		visible_ids = visible_ids,
		nodes_by_id = vim.tbl_extend("force", {}, tree.by_id),
	}
	return snapshot, lines, real
end

T["executor: delete + create at same path in one :w replaces with new empty file"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { ["a.lua"] = "old_content" })
		local snapshot, _, real = build_snapshot(dir)
		local res = diff.compute(snapshot, { "a.lua" }, 2)
		local ex_ok, errs = executor.execute(res.ops, { delete_to_trash = false, lsp_rename = false })
		expect.equality(ex_ok, true)
		expect.equality(errs, {})
		expect.equality(H.exists(real .. "/a.lua"), true)
		expect.equality(H.read_file(real .. "/a.lua"), "")
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["executor: delete a.lua + rename b.lua -> a.lua succeeds in one :w"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { ["a.lua"] = "old_a", ["b.lua"] = "from_b" })
		local snapshot, lines, real = build_snapshot(dir)
		local b_line = lines[2]:gsub("b%.lua$", "a.lua")
		local res = diff.compute(snapshot, { b_line }, 2)
		local ex_ok, errs = executor.execute(res.ops, { delete_to_trash = false, lsp_rename = false })
		expect.equality(ex_ok, true)
		expect.equality(errs, {})
		expect.equality(H.exists(real .. "/b.lua"), false)
		expect.equality(H.read_file(real .. "/a.lua"), "from_b")
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["executor: move a/ -> b/ + create new a/ succeeds in one :w"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { a = { ["x.lua"] = "keep" } })
		local snapshot, lines, real = build_snapshot(dir)
		local edited = {
			lines[1]:gsub("a/$", "b/"),
			"a/",
		}
		local res = diff.compute(snapshot, edited, 2)
		local ex_ok, errs = executor.execute(res.ops, { delete_to_trash = false, lsp_rename = false })
		expect.equality(ex_ok, true)
		expect.equality(errs, {})
		expect.equality(H.read_file(real .. "/b/x.lua"), "keep")
		expect.equality(vim.fn.isdirectory(real .. "/a"), 1)
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["executor: rename parent dir + copy child inside renamed dir succeeds in one :w"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { src = { ["a.lua"] = "alpha" } })
		local snapshot, lines, real = build_snapshot(dir, { "src" })
		local edited = {
			(lines[1]:gsub("src/$", "lib/")),
			lines[2],
			(lines[2]:gsub("a%.lua$", "a_copy.lua")),
		}
		local res = diff.compute(snapshot, edited, 2)
		local ex_ok, errs = executor.execute(res.ops, { delete_to_trash = false, lsp_rename = false })
		expect.equality(ex_ok, true)
		expect.equality(errs, {})
		expect.equality(H.read_file(real .. "/lib/a.lua"), "alpha")
		expect.equality(H.read_file(real .. "/lib/a_copy.lua"), "alpha")
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

return T
