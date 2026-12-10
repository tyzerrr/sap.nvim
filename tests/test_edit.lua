local MiniTest = require("mini.test")
local expect = MiniTest.expect
local H = require("tests.helpers")

local node_mod = require("sap.tree.node")
local scanner = require("sap.tree.scanner")
local render = require("sap.buffer.render")
local parser = require("sap.buffer.parser")
local diff = require("sap.buffer.diff")
local executor = require("sap.fs.executor")

local T = MiniTest.new_set()

--- テスト用にルートと指定サブディレクトリをロードした tree + snapshot を作る。
local function build_tree_and_snapshot(root_dir, expanded_rel_dirs)
	local tree = node_mod.new(root_dir)
	tree:set_children(tree.root, assert(scanner.scan_dir_sync(root_dir)))
	for _, rel in ipairs(expanded_rel_dirs or {}) do
		local p = node_mod.join_path(root_dir, rel)
		local dir_node = tree.by_path[p]
		if dir_node then
			dir_node.expanded = true
			tree:set_children(dir_node, assert(scanner.scan_dir_sync(p)))
		end
	end
	local rows = tree:visible_rows({ show_hidden = false })
	local lines = {}
	local visible_ids = {}
	for i, r in ipairs(rows) do
		lines[i] = render.format_line(r, 2)
		visible_ids[r.node.id] = true
	end
	return tree,
		{
			root_path = root_dir,
			visible_ids = visible_ids,
			nodes_by_id = vim.tbl_extend("force", {}, tree.by_id),
		},
		lines
end

T["parser: rejects path traversal and duplicate targets"] = function()
	local _, errors = parser.parse({
		"../escape.lua",
		"foo.lua",
		"foo.lua",
	}, "/tmp/proj", 2)
	expect.equality(#errors, 2)
end

T["edit: create file, nested file, and empty dir"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { ["exist.lua"] = "ok" })
		local _, snap, lines = build_tree_and_snapshot(dir)
		lines[#lines + 1] = "new.lua"
		lines[#lines + 1] = "deep/sub/nested.lua"
		lines[#lines + 1] = "empty_dir/"

		local res = diff.compute(snap, lines, 2)
		expect.equality(#res.errors, 0)
		expect.equality(#res.ops, 3)

		local exec_ok, exec_errs = executor.execute(res.ops, { delete_to_trash = false, lsp_rename = false })
		expect.equality(exec_ok, true)
		expect.equality(#exec_errs, 0)
		expect.equality(H.exists(dir .. "/new.lua"), true)
		expect.equality(H.exists(dir .. "/deep/sub/nested.lua"), true)
		expect.equality(vim.fn.isdirectory(dir .. "/empty_dir"), 1)
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["edit: rename, move across dirs, and copy (yy->p)"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, {
			src = { ["a.lua"] = "alpha" },
			dst = {},
			["keep.lua"] = "keep_content",
		})
		local tree, snap, lines = build_tree_and_snapshot(dir, { "src", "dst" })
		local a_id = tree.by_path[dir .. "/src/a.lua"].id
		local keep_id = tree.by_path[dir .. "/keep.lua"].id

		-- a.lua を dst/ へ移動しつつリネーム、keep.lua は原本を残しつつ dst/ へコピー
		local edited = {
			string.format("/%04d dst/", tree.by_path[dir .. "/dst"].id),
			string.format("  /%04d a_moved.lua", a_id),
			string.format("  /%04d keep_copy.lua", keep_id),
			string.format("/%04d src/", tree.by_path[dir .. "/src"].id),
			string.format("/%04d keep.lua", keep_id),
		}

		local res = diff.compute(snap, edited, 2)
		expect.equality(#res.errors, 0)
		local exec_ok, exec_errs = executor.execute(res.ops, { delete_to_trash = false, lsp_rename = false })
		expect.equality(exec_ok, true)
		expect.equality(#exec_errs, 0)

		expect.equality(H.exists(dir .. "/src/a.lua"), false)
		expect.equality(H.read_file(dir .. "/dst/a_moved.lua"), "alpha")
		expect.equality(H.read_file(dir .. "/keep.lua"), "keep_content")
		expect.equality(H.read_file(dir .. "/dst/keep_copy.lua"), "keep_content")
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["edit: swap cycle (a <-> b) and chained rename (c -> d, d -> e)"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, {
			["a.txt"] = "content_a",
			["b.txt"] = "content_b",
			["c.txt"] = "content_c",
			["d.txt"] = "content_d",
		})
		local tree, snap = build_tree_and_snapshot(dir)
		local edited = {
			string.format("/%04d b.txt", tree.by_path[dir .. "/a.txt"].id),
			string.format("/%04d a.txt", tree.by_path[dir .. "/b.txt"].id),
			string.format("/%04d d.txt", tree.by_path[dir .. "/c.txt"].id),
			string.format("/%04d e.txt", tree.by_path[dir .. "/d.txt"].id),
		}

		local res = diff.compute(snap, edited, 2)
		expect.equality(#res.errors, 0)
		local exec_ok, exec_errs = executor.execute(res.ops, { delete_to_trash = false, lsp_rename = false })
		expect.equality(exec_ok, true)
		expect.equality(#exec_errs, 0)

		expect.equality(H.read_file(dir .. "/a.txt"), "content_b")
		expect.equality(H.read_file(dir .. "/b.txt"), "content_a")
		expect.equality(H.exists(dir .. "/c.txt"), false)
		expect.equality(H.read_file(dir .. "/d.txt"), "content_c")
		expect.equality(H.read_file(dir .. "/e.txt"), "content_d")
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["edit: simultaneous parent dir rename + child file rename"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, {
			old_dir = {
				["stay.lua"] = "stay",
				["old_child.lua"] = "child",
			},
		})
		local tree, snap = build_tree_and_snapshot(dir, { "old_dir" })
		local edited = {
			string.format("/%04d new_dir/", tree.by_path[dir .. "/old_dir"].id),
			string.format("  /%04d stay.lua", tree.by_path[dir .. "/old_dir/stay.lua"].id),
			string.format("  /%04d new_child.lua", tree.by_path[dir .. "/old_dir/old_child.lua"].id),
		}

		local res = diff.compute(snap, edited, 2)
		expect.equality(#res.errors, 0)
		local exec_ok, exec_errs = executor.execute(res.ops, { delete_to_trash = false, lsp_rename = false })
		expect.equality(exec_ok, true)
		expect.equality(#exec_errs, 0)

		expect.equality(H.exists(dir .. "/old_dir"), false)
		expect.equality(H.read_file(dir .. "/new_dir/stay.lua"), "stay")
		expect.equality(H.read_file(dir .. "/new_dir/new_child.lua"), "child")
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["edit: rescue child file while deleting parent dir"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, {
			doomed = {
				["rescue.lua"] = "saved",
				["gone.lua"] = "bye",
			},
		})
		local tree, snap = build_tree_and_snapshot(dir, { "doomed" })
		-- doomed/ 行は消すが、rescue.lua だけルート階層へ移動して救出
		local edited = {
			string.format("/%04d rescue.lua", tree.by_path[dir .. "/doomed/rescue.lua"].id),
		}

		local res = diff.compute(snap, edited, 2)
		expect.equality(#res.errors, 0)
		local exec_ok, exec_errs = executor.execute(res.ops, { delete_to_trash = false, lsp_rename = false })
		expect.equality(exec_ok, true)
		expect.equality(#exec_errs, 0)

		expect.equality(H.exists(dir .. "/doomed"), false)
		expect.equality(H.read_file(dir .. "/rescue.lua"), "saved")
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["edit: filtered mode protects non-visible nodes from accidental deletion"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, {
			["visible.lua"] = "vis",
			["hidden_by_filter.lua"] = "safe",
		})
		local tree = node_mod.new(dir)
		tree:set_children(tree.root, assert(scanner.scan_dir_sync(dir)))

		local vis_node = tree.by_path[dir .. "/visible.lua"]
		-- 検索フィルタで visible.lua のみ表示中というスナップショット
		local snap = {
			root_path = dir,
			visible_ids = { [vis_node.id] = true },
			nodes_by_id = vim.tbl_extend("force", {}, tree.by_id),
		}

		-- visible.lua をリネームしただけ（hidden_by_filter.lua はバッファに存在しない）
		local edited = {
			string.format("/%04d visible_renamed.lua", vis_node.id),
		}

		local res = diff.compute(snap, edited, 2)
		expect.equality(#res.deleted_ops, 0)
		local exec_ok, exec_errs = executor.execute(res.ops, { delete_to_trash = false, lsp_rename = false })
		expect.equality(exec_ok, true)
		expect.equality(#exec_errs, 0)

		expect.equality(H.read_file(dir .. "/visible_renamed.lua"), "vis")
		expect.equality(H.read_file(dir .. "/hidden_by_filter.lua"), "safe")
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

return T
