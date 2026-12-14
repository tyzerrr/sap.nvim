local MiniTest = require("mini.test")
local expect = MiniTest.expect
local H = require("tests.helpers")

local sap = require("sap")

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

return T
