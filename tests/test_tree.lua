local MiniTest = require("mini.test")
local expect = MiniTest.expect
local H = require("tests.helpers")

local config = require("sap.config")
local node_mod = require("sap.tree.node")
local scanner = require("sap.tree.scanner")
local render = require("sap.buffer.render")
local highlights = require("sap.status.highlights")

local T = MiniTest.new_set({
	hooks = {
		pre_case = function()
			config.setup({})
			highlights.setup()
		end,
	},
})

T["node: normalize_path and ensure_node preserves id across refreshes"] = function()
	expect.equality(node_mod.normalize_path("/tmp/foo///bar/"), "/tmp/foo/bar")
	expect.equality(node_mod.normalize_path("/"), "/")

	local tree = node_mod.new("/tmp/proj/")
	tree:set_children(tree.root, {
		{ name = "b.lua", type = "file" },
		{ name = "src", type = "directory" },
		{ name = "a.lua", type = "file" },
	})

	-- ディレクトリ優先 -> 名前順
	expect.equality(tree.root.children[1].name, "src")
	expect.equality(tree.root.children[2].name, "a.lua")
	expect.equality(tree.root.children[3].name, "b.lua")

	local src_id = tree.root.children[1].id
	local a_id = tree.root.children[2].id

	-- リフレッシュしても残存ノードの ID は変わらない
	tree:set_children(tree.root, {
		{ name = "src", type = "directory" },
		{ name = "a.lua", type = "file" },
		{ name = "c.lua", type = "file" },
	})
	expect.equality(tree.by_path["/tmp/proj/src"].id, src_id)
	expect.equality(tree.by_path["/tmp/proj/a.lua"].id, a_id)
	expect.equality(tree.by_path["/tmp/proj/b.lua"], nil)
end

T["node: visible_rows respects expansion and show_hidden"] = function()
	local tree = node_mod.new("/tmp/proj")
	tree:set_children(tree.root, {
		{ name = ".git", type = "directory" },
		{ name = "lua", type = "directory" },
		{ name = "init.lua", type = "file" },
	})
	local lua_dir = tree.by_path["/tmp/proj/lua"]
	tree:set_children(lua_dir, {
		{ name = "app.lua", type = "file" },
	})

	-- 未展開・隠しファイル非表示
	local rows = tree:visible_rows({ show_hidden = false })
	expect.equality(#rows, 2)
	expect.equality(rows[1].node.name, "lua")
	expect.equality(rows[2].node.name, "init.lua")

	-- 展開・隠しファイル表示
	lua_dir.expanded = true
	local rows2 = tree:visible_rows({ show_hidden = true })
	expect.equality(#rows2, 4)
	expect.equality(rows2[1].node.name, ".git")
	expect.equality(rows2[2].node.name, "lua")
	expect.equality(rows2[3].node.name, "app.lua")
	expect.equality(rows2[3].depth, 2)
	expect.equality(rows2[4].node.name, "init.lua")
end

T["node: build_filtered_rows builds slim tree with ancestor dirs and local match positions"] = function()
	local tree = node_mod.new("/tmp/proj")
	local rows = tree:build_filtered_rows({
		{ rel_path = "lua/sap/search/matcher.lua", score = 100, positions = { 16, 17, 18 } },
		{ rel_path = "README.md", score = 50, positions = { 1, 2 } },
	})

	-- スコアが高い枝（lua/sap/search/matcher.lua）が先に並ぶ
	expect.equality(rows[1].node.name, "lua")
	expect.equality(rows[2].node.name, "sap")
	expect.equality(rows[3].node.name, "search")
	expect.equality(rows[4].node.name, "matcher.lua")
	expect.equality(rows[4].is_match, true)
	-- "lua/sap/search/" は 15 bytes なので 16,17,18 -> ローカル位置 1,2,3
	expect.equality(rows[4].match_positions, { 1, 2, 3 })
	expect.equality(rows[5].node.name, "README.md")
	expect.equality(rows[5].match_positions, { 1, 2 })
end

T["scanner: scans real directory sync and async including symlinks"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, {
			sub = { ["nested.txt"] = "hello" },
			["file.lua"] = "return 1",
		})
		vim.uv.fs_symlink(dir .. "/file.lua", dir .. "/link_file.lua")
		vim.uv.fs_symlink(dir .. "/sub", dir .. "/link_dir")

		local entries, serr = scanner.scan_dir_sync(dir)
		expect.equality(serr, nil)
		local by_name = {}
		for _, e in ipairs(entries) do
			by_name[e.name] = e
		end
		expect.equality(by_name["sub"].type, "directory")
		expect.equality(by_name["file.lua"].type, "file")
		expect.equality(by_name["link_file.lua"].type, "link")
		expect.equality(by_name["link_file.lua"].link_target_type, "file")
		expect.equality(by_name["link_dir"].type, "link")
		expect.equality(by_name["link_dir"].link_target_type, "directory")

		-- 非同期スキャンも同一結果を返す
		local async_entries = nil
		scanner.scan_dir_async(dir, function(res)
			async_entries = res
		end)
		H.wait_until(function()
			return async_entries ~= nil
		end)
		expect.equality(#async_entries, #entries)
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

--- 装飾済みバッファから、名前ごとにアイコンの表示列（インデント + 罫線プレフィックスの幅）を集める。
---@param buf integer
---@return table<string, integer>
local function icon_columns(buf)
	local columns = {}
	for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
		local indent_len, _, _, name = render.parse_line_layout(line)
		local marks = vim.api.nvim_buf_get_extmarks(buf, render.NS, { i - 1, 0 }, { i - 1, -1 }, { details = true })
		for _, mark in ipairs(marks) do
			if mark[4].virt_text_pos == "inline" then
				columns[name] = indent_len + vim.fn.strdisplaywidth(mark[4].virt_text[1][1])
			end
		end
	end
	return columns
end

T["render: indents children below their directory and aligns siblings"] = function()
	local tree = node_mod.new("/tmp/proj")
	tree:set_children(tree.root, {
		{ name = "lua", type = "directory" },
		{ name = "README.md", type = "file" },
	})
	local lua_dir = tree.by_path["/tmp/proj/lua"]
	lua_dir.expanded = true
	tree:set_children(lua_dir, {
		{ name = "sap", type = "directory" },
		{ name = "init.lua", type = "file" },
	})
	local sap_dir = tree.by_path["/tmp/proj/lua/sap"]
	sap_dir.expanded = true
	tree:set_children(sap_dir, {
		{ name = "state.lua", type = "file" },
	})

	local rows = tree:visible_rows({ show_hidden = false })
	local buf = vim.api.nvim_create_buf(false, true)
	render.write_lines(buf, rows, { clear_undo = true })
	vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "new_root.lua", "  new_child.lua" })
	render.apply_decorations(buf, { rows = rows })

	local col = icon_columns(buf)
	expect.equality(col["README.md"], col["lua/"])
	expect.equality(col["init.lua"], col["sap/"])
	expect.equality(col["state.lua"], col["sap/"] + 2)
	expect.equality(col["new_root.lua"], col["lua/"])
	expect.equality(col["new_child.lua"], col["sap/"])
	vim.api.nvim_buf_delete(buf, { force = true })
end

T["render: formats conceal IDs, parses layout, and sets 3-layer highlights"] = function()
	local tree = node_mod.new("/tmp/proj")
	tree:set_children(tree.root, {
		{ name = "src", type = "directory" },
		{ name = "main.lua", type = "file" },
	})
	local src = tree.by_path["/tmp/proj/src"]
	src.expanded = true
	tree:set_children(src, {
		{ name = "app.lua", type = "file" },
	})

	local rows = tree:visible_rows({ show_hidden = false })
	local buf = vim.api.nvim_create_buf(false, true)
	render.write_lines(buf, rows, { clear_undo = true })

	local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
	expect.equality(#lines, 3)

	local indent1, id1, col1, name1 = render.parse_line_layout(lines[1])
	expect.equality(indent1, 0)
	expect.equality(id1, src.id)
	expect.equality(name1, "src/")
	expect.equality(col1, 6)

	local indent2, id2, _, name2 = render.parse_line_layout(lines[2])
	expect.equality(indent2, 2)
	expect.equality(id2, tree.by_path["/tmp/proj/src/app.lua"].id)
	expect.equality(name2, "app.lua")

	-- Pending > Git > Normal の優先度で extmark が貼られることを確認
	render.apply_decorations(buf, {
		rows = rows,
		pending_by_line = {
			[2] = { type = "rename", hint = "← old.lua" },
		},
		git_status = {
			["/tmp/proj/src/app.lua"] = "M",
			["/tmp/proj/main.lua"] = "A",
		},
		buf_modified = {
			["/tmp/proj/main.lua"] = true,
		},
	})

	local marks = vim.api.nvim_buf_get_extmarks(buf, render.NS, 0, -1, { details = true })
	local has_pending_hl = false
	local has_git_hl = false
	local has_buf_mod = false
	for _, m in ipairs(marks) do
		local d = m[4]
		if m[2] == 1 and d.hl_group == "SapPendingRename" then
			has_pending_hl = true
		end
		if m[2] == 2 and d.hl_group == "SapGitAdded" then
			has_git_hl = true
		end
		if m[2] == 2 and d.virt_text_pos == "eol" then
			for _, chunk in ipairs(d.virt_text or {}) do
				if chunk[2] == "SapBufModified" then
					has_buf_mod = true
				end
			end
		end
	end
	expect.equality(has_pending_hl, true)
	expect.equality(has_git_hl, true)
	expect.equality(has_buf_mod, true)

	vim.api.nvim_buf_delete(buf, { force = true })
end

T["node: invalidates descendant cache on dir->file type change and preserves symlink metadata in search"] = function()
	local tree = node_mod.new("/tmp/proj")
	tree:set_children(tree.root, {
		{ name = "d", type = "directory" },
		{ name = "link.lua", type = "link", link_target_type = "file" },
	})
	local d = tree.by_path["/tmp/proj/d"]
	d.expanded = true
	tree:set_children(d, { { name = "x.lua", type = "file" } })
	expect.no_equality(tree.by_path["/tmp/proj/d/x.lua"], nil)

	-- d が file に変わったとき子孫キャッシュを破棄する
	tree:set_children(tree.root, {
		{ name = "d", type = "file" },
		{ name = "link.lua", type = "link", link_target_type = "file" },
	})
	expect.equality(tree.by_path["/tmp/proj/d/x.lua"], nil)
	expect.equality(d.children, nil)
	expect.equality(d.loaded, false)
	expect.equality(d.expanded, false)

	-- 検索行構築でも既存 symlink の種別を壊さない
	local rows = tree:build_filtered_rows({
		{ rel_path = "link.lua", score = 10, positions = { 1, 2 } },
	})
	expect.equality(rows[1].node.type, "link")
	expect.equality(rows[1].node.link_target_type, "file")

	-- POSIX 環境ではバックスラッシュを保持する
	if vim.fn.has("win32") == 0 then
		expect.equality(node_mod.normalize_path("/tmp/a\\b"), "/tmp/a\\b")
	end
end

T["render: restores undolevels even if write_lines fails on nomodifiable buffer"] = function()
	local tree = node_mod.new("/tmp/proj")
	tree:set_children(tree.root, { { name = "a.lua", type = "file" } })
	local rows = tree:visible_rows()

	local buf = vim.api.nvim_create_buf(false, true)
	vim.api.nvim_set_option_value("undolevels", 500, { buf = buf })
	vim.api.nvim_set_option_value("modifiable", false, { buf = buf })

	local ok = pcall(render.write_lines, buf, rows, { clear_undo = true })
	expect.equality(ok, false)
	expect.equality(vim.api.nvim_get_option_value("undolevels", { buf = buf }), 500)

	vim.api.nvim_buf_delete(buf, { force = true })
end

return T
