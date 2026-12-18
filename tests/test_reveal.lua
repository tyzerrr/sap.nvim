local MiniTest = require("mini.test")
local expect = MiniTest.expect
local H = require("tests.helpers")

local sap = require("sap")

local uv = vim.uv or vim.loop

local T = MiniTest.new_set({
	hooks = {
		pre_case = function()
			sap.close()
			sap.setup({
				fs = { delete_to_trash = false, confirm = "never", lsp_rename = false },
				status = { watch = false, git = false },
			})
		end,
		post_case = function()
			sap.close()
			sap.setup({})
		end,
	},
})

T["reveal: opening sap while editing a nested file expands ancestors and focuses that file"] = function()
	local dir = H.create_tmpdir()
	local fbuf
	local ok, err = pcall(function()
		H.populate(dir, {
			alpha = { ["first.lua"] = "1" },
			src = {
				nested = {
					["a.lua"] = "a",
					["target.lua"] = "return true",
				},
			},
			["README.md"] = "# doc",
		})
		local target_path = dir .. "/src/nested/target.lua"
		vim.cmd("edit " .. vim.fn.fnameescape(target_path))
		fbuf = vim.api.nvim_get_current_buf()

		local s = sap.open({ path = dir, kind = "sidebar" })
		local focused = s:node_at_cursor()
		expect.equality(focused ~= nil, true)
		expect.equality(focused.path, s.root_path .. "/src/nested/target.lua")
		expect.equality(s.tree.by_path[s.root_path .. "/src"].expanded, true)
		expect.equality(s.tree.by_path[s.root_path .. "/src/nested"].expanded, true)
		-- 他の無関係なディレクトリは勝手に展開されない
		expect.equality(s.tree.by_path[s.root_path .. "/alpha"].expanded, false)
	end)
	sap.close()
	if fbuf and vim.api.nvim_buf_is_valid(fbuf) then
		pcall(vim.api.nvim_buf_delete, fbuf, { force = true })
	end
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["reveal: opening sap on a hidden file reveals it even when show_hidden is false"] = function()
	local dir = H.create_tmpdir()
	local fbuf
	local ok, err = pcall(function()
		H.populate(dir, {
			[".github"] = {
				workflows = {
					["ci.yml"] = "name: CI",
				},
			},
			["main.lua"] = "return 1",
		})
		vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/.github/workflows/ci.yml"))
		fbuf = vim.api.nvim_get_current_buf()

		local s = sap.open({ path = dir, kind = "sidebar" })
		local focused = s:node_at_cursor()
		expect.equality(s.show_hidden, true)
		expect.equality(focused ~= nil, true)
		expect.equality(focused.path, s.root_path .. "/.github/workflows/ci.yml")
	end)
	sap.close()
	if fbuf and vim.api.nvim_buf_is_valid(fbuf) then
		pcall(vim.api.nvim_buf_delete, fbuf, { force = true })
	end
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["reveal: unsaved new file falls back to deepest existing ancestor and outside file stays at row 1"] = function()
	local dir = H.create_tmpdir()
	local other = H.create_tmpdir()
	local fbuf1, fbuf2
	local ok, err = pcall(function()
		H.populate(dir, {
			a_dir = { ["existing.lua"] = "x" },
			z_dir = { ["other.lua"] = "y" },
		})
		H.populate(other, { ["outside.lua"] = "out" })

		-- 1. ディスクに未作成の新規ファイル編集中は最深の既存親ディレクトリ (z_dir) へフォーカス
		vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/z_dir/not_yet_saved.lua"))
		fbuf1 = vim.api.nvim_get_current_buf()
		local s1 = sap.open({ path = dir, kind = "sidebar" })
		local focused1 = s1:node_at_cursor()
		expect.equality(focused1 ~= nil, true)
		expect.equality(focused1.path, s1.root_path .. "/z_dir")
		sap.close()

		-- 2. root 外のファイルを開いている場合はエラーにならず先頭行から始まる
		vim.cmd("edit " .. vim.fn.fnameescape(other .. "/outside.lua"))
		fbuf2 = vim.api.nvim_get_current_buf()
		local s2 = sap.open({ path = dir, kind = "sidebar" })
		expect.equality(vim.api.nvim_win_get_cursor(s2.win)[1], 1)
	end)
	sap.close()
	if fbuf1 and vim.api.nvim_buf_is_valid(fbuf1) then
		pcall(vim.api.nvim_buf_delete, fbuf1, { force = true })
	end
	if fbuf2 and vim.api.nvim_buf_is_valid(fbuf2) then
		pcall(vim.api.nvim_buf_delete, fbuf2, { force = true })
	end
	H.rm_rf(dir)
	H.rm_rf(other)
	if not ok then
		error(err)
	end
end

T["reveal: can be disabled via config/opts and works when refocusing open explorer or via sap.reveal()"] = function()
	local dir = H.create_tmpdir()
	local fbuf1, fbuf2
	local ok, err = pcall(function()
		H.populate(dir, {
			sub1 = { ["one.lua"] = "1" },
			sub2 = { ["two.lua"] = "2" },
		})
		vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/sub2/two.lua"))
		fbuf2 = vim.api.nvim_get_current_buf()
		local edit_win = vim.api.nvim_get_current_win()

		-- 1. opts.reveal = false で展開・フォーカスを抑止できる
		local s_no = sap.open({ path = dir, kind = "sidebar", reveal = false })
		expect.equality(s_no.tree.by_path[s_no.root_path .. "/sub2"].expanded, false)
		expect.equality(vim.api.nvim_win_get_cursor(s_no.win)[1], 1)
		sap.close()

		-- 2. config view.reveal_on_open = false でも抑止できる
		sap.setup({
			view = { reveal_on_open = false },
			fs = { delete_to_trash = false, confirm = "never", lsp_rename = false },
			status = { watch = false, git = false },
		})
		local s_cfg = sap.open({ path = dir, kind = "sidebar" })
		expect.equality(s_cfg.tree.by_path[s_cfg.root_path .. "/sub2"].expanded, false)

		-- 3. 既に開いている状態で別ファイルの編集ウィンドウから sap.reveal() を呼ぶと対象ファイルへフォーカス
		vim.api.nvim_set_current_win(edit_win)
		vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/sub1/one.lua"))
		fbuf1 = vim.api.nvim_get_current_buf()
		local s_rev = sap.reveal()
		expect.equality(s_rev, s_cfg)
		expect.equality(s_rev:node_at_cursor().path, s_rev.root_path .. "/sub1/one.lua")
	end)
	sap.close()
	if fbuf1 and vim.api.nvim_buf_is_valid(fbuf1) then
		pcall(vim.api.nvim_buf_delete, fbuf1, { force = true })
	end
	if fbuf2 and vim.api.nvim_buf_is_valid(fbuf2) then
		pcall(vim.api.nvim_buf_delete, fbuf2, { force = true })
	end
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

local function cleanup_case(dirs)
	sap.close()
	pcall(vim.cmd, "silent! tabonly!")
	pcall(vim.cmd, "silent! only!")
	pcall(vim.cmd, "enew!")
	for _, b in ipairs(vim.api.nvim_list_bufs()) do
		if b ~= vim.api.nvim_get_current_buf() then
			pcall(vim.api.nvim_buf_delete, b, { force = true })
		end
	end
	for _, d in ipairs(dirs) do
		H.rm_rf(d)
	end
end

local function show_scratch_in_current_win()
	vim.api.nvim_win_set_buf(0, vim.api.nvim_create_buf(false, true))
end

T["reveal: opening from a nofile window focuses the file shown in the previous window"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { sub = { ["file.lua"] = "1" }, ["top.lua"] = "t" })
		vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/sub/file.lua"))
		vim.cmd("vsplit")
		show_scratch_in_current_win()

		local s = sap.open({ path = dir, kind = "sidebar" })

		expect.equality(s:node_at_cursor().path, s.root_path .. "/sub/file.lua")
	end)
	cleanup_case({ dir })
	if not ok then
		error(err)
	end
end

T["reveal: opening from a nofile window after another nofile window focuses a file window in the same tab"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { sub = { ["file.lua"] = "1" }, ["top.lua"] = "t" })
		vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/sub/file.lua"))
		-- agent-review のように「ツリー窓 → BASE 窓（どちらも nofile）」と移動した後の状態を再現する。
		vim.cmd("vsplit")
		show_scratch_in_current_win()
		vim.cmd("vsplit")
		show_scratch_in_current_win()

		local s = sap.open({ path = dir, kind = "sidebar" })

		expect.equality(s:node_at_cursor().path, s.root_path .. "/sub/file.lua")
	end)
	cleanup_case({ dir })
	if not ok then
		error(err)
	end
end

T["reveal: toggle while sap is open in another tab reopens it in the current tab focused on the current file"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { sub = { ["file.lua"] = "1" }, ["top.lua"] = "t" })
		vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/top.lua"))
		sap.open({ path = dir, kind = "sidebar" })
		vim.cmd("tabnew " .. vim.fn.fnameescape(dir .. "/sub/file.lua"))
		local tab2 = vim.api.nvim_get_current_tabpage()

		local s = sap.toggle()

		expect.equality(s ~= nil, true)
		expect.equality(vim.api.nvim_win_get_tabpage(s.win), tab2)
		expect.equality(s:node_at_cursor().path, s.root_path .. "/sub/file.lua")
	end)
	cleanup_case({ dir })
	if not ok then
		error(err)
	end
end

T["reveal: open while sap is open in another tab stays in the current tab focused on the current file"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { sub = { ["file.lua"] = "1" }, ["top.lua"] = "t" })
		vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/top.lua"))
		sap.open({ path = dir, kind = "sidebar" })
		vim.cmd("tabnew " .. vim.fn.fnameescape(dir .. "/sub/file.lua"))
		local tab2 = vim.api.nvim_get_current_tabpage()

		local s = sap.open()

		expect.equality(vim.api.nvim_get_current_tabpage(), tab2)
		expect.equality(vim.api.nvim_win_get_tabpage(s.win), tab2)
		expect.equality(s:node_at_cursor().path, s.root_path .. "/sub/file.lua")
	end)
	cleanup_case({ dir })
	if not ok then
		error(err)
	end
end

T["reveal: file inside a symlinked directory pointing outside root focuses the path under the link"] = function()
	local dir = H.create_tmpdir()
	local other = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { ["top.lua"] = "t" })
		H.populate(other, { lib = { ["ext.lua"] = "e" } })
		assert(uv.fs_symlink(other .. "/lib", dir .. "/linkdir"))
		vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/linkdir/ext.lua"))

		local s = sap.open({ path = dir, kind = "sidebar" })

		expect.equality(s:node_at_cursor().path, s.root_path .. "/linkdir/ext.lua")
	end)
	cleanup_case({ dir, other })
	if not ok then
		error(err)
	end
end

T["reveal: symlinked file pointing outside root focuses the link itself"] = function()
	local dir = H.create_tmpdir()
	local other = H.create_tmpdir()
	local ok, err = pcall(function()
		-- リンクがたまたま先頭行にならないよう、ソート順で前に来るファイルを置く。
		H.populate(dir, { ["a_first.lua"] = "a" })
		H.populate(other, { ["ext.lua"] = "e" })
		assert(uv.fs_symlink(other .. "/ext.lua", dir .. "/extlink.lua"))
		vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/extlink.lua"))

		local s = sap.open({ path = dir, kind = "sidebar" })

		expect.equality(s:node_at_cursor().path, s.root_path .. "/extlink.lua")
	end)
	cleanup_case({ dir, other })
	if not ok then
		error(err)
	end
end

T["reveal: symlinked file pointing inside root focuses the link rather than its target"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { src = { ["real.lua"] = "r" } })
		assert(uv.fs_symlink("src/real.lua", dir .. "/AGENTS_LINK.lua"))
		vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/AGENTS_LINK.lua"))

		local s = sap.open({ path = dir, kind = "sidebar" })

		expect.equality(s:node_at_cursor().path, s.root_path .. "/AGENTS_LINK.lua")
	end)
	cleanup_case({ dir })
	if not ok then
		error(err)
	end
end

T["reveal: symlinked file inside a symlinked directory pointing outside root focuses the file link"] = function()
	local dir = H.create_tmpdir()
	local other = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { ["top.lua"] = "t" })
		H.populate(other, { lib = { ["a_first.lua"] = "a" }, targets = { ["actual.lua"] = "x" } })
		assert(uv.fs_symlink(other .. "/lib", dir .. "/linkdir"))
		assert(uv.fs_symlink(other .. "/targets/actual.lua", other .. "/lib/filelink.lua"))
		vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/linkdir/filelink.lua"))

		local s = sap.open({ path = dir, kind = "sidebar" })

		expect.equality(s:node_at_cursor().path, s.root_path .. "/linkdir/filelink.lua")
	end)
	cleanup_case({ dir, other })
	if not ok then
		error(err)
	end
end

T["reveal: file created outside nvim in an already loaded directory is still revealed"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { sub = { ["a.lua"] = "a" } })
		vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/sub/a.lua"))
		local s = sap.open({ path = dir, kind = "sidebar" })
		vim.cmd("wincmd p")
		-- watcher 無効時（または折り畳み後に監視が外れた時）は、ツリーのキャッシュに新規ファイルが載らない。
		H.populate(dir, { sub = { ["b.lua"] = "b" } })
		vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/sub/b.lua"))

		sap.reveal()

		expect.equality(s:node_at_cursor().path, s.root_path .. "/sub/b.lua")
	end)
	cleanup_case({ dir })
	if not ok then
		error(err)
	end
end

T["reveal: toggle while sap has unsaved edits in another tab keeps the current tab and the edits"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { sub = { ["file.lua"] = "1" }, ["top.lua"] = "t" })
		vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/top.lua"))
		local s = sap.open({ path = dir, kind = "sidebar" })
		vim.api.nvim_buf_set_lines(s.buf, -1, -1, false, { "unsaved_new.lua" })
		vim.cmd("tabnew " .. vim.fn.fnameescape(dir .. "/sub/file.lua"))
		local tab2 = vim.api.nvim_get_current_tabpage()

		sap.toggle()

		expect.equality(vim.api.nvim_get_current_tabpage(), tab2)
		expect.equality(s.closed, false)
		expect.equality(s:has_pending_changes(), true)
	end)
	cleanup_case({ dir })
	if not ok then
		error(err)
	end
end

T["reveal: root opened through a symlink still reveals files under a symlinked subdirectory"] = function()
	local base = H.create_tmpdir()
	local other = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(base, { real_root = { ["top.lua"] = "t" } })
		H.populate(other, { lib = { ["ext.lua"] = "e" } })
		assert(uv.fs_symlink(base .. "/real_root", base .. "/root_link"))
		assert(uv.fs_symlink(other .. "/lib", base .. "/real_root/linkdir"))
		vim.cmd("edit " .. vim.fn.fnameescape(base .. "/root_link/linkdir/ext.lua"))

		local s = sap.open({ path = base .. "/root_link", kind = "sidebar" })

		expect.equality(s:node_at_cursor().path, s.root_path .. "/linkdir/ext.lua")
	end)
	cleanup_case({ base, other })
	if not ok then
		error(err)
	end
end

return T
