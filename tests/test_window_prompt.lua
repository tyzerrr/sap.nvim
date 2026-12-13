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

T["ui edge: open_file skips floating windows and splits instead"] = function()
	local dir = H.create_tmpdir()
	local nwin
	local ok, err = pcall(function()
		H.populate(dir, { ["a.lua"] = "a" })
		local orig_win = vim.api.nvim_get_current_win()
		local s = sap.open({ path = dir, kind = "sidebar", position = "left" })

		local nbuf = vim.api.nvim_create_buf(false, true)
		nwin = vim.api.nvim_open_win(nbuf, false, { relative = "editor", row = 1, col = 1, width = 20, height = 2 })
		vim.api.nvim_win_close(orig_win, true)

		local node = s.tree.by_path[s.root_path .. "/a.lua"]
		s:open_file(node)
		local cur_win = vim.api.nvim_get_current_win()
		local wcfg = vim.api.nvim_win_get_config(cur_win)
		expect.no_equality(cur_win, nwin)
		expect.equality(wcfg.relative or "", "")
	end)
	if nwin and vim.api.nvim_win_is_valid(nwin) then
		pcall(vim.api.nvim_win_close, nwin, true)
	end
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["ui edge: closing search prompt externally via :q clears filter and prompt ref"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { ["alpha.lua"] = "a", ["beta.lua"] = "b" })
		local s = sap.open({ path = dir, kind = "sidebar" })
		s:open_search()
		vim.api.nvim_buf_set_lines(s.prompt.buf, 0, -1, false, { "alpha" })
		vim.api.nvim_exec_autocmds("TextChanged", { buffer = s.prompt.buf })
		H.wait_until(function()
			return s.search_query == "alpha" and s.search_matches and #s.search_matches == 1
		end, 3000)

		vim.api.nvim_win_close(s.prompt.win, true)
		H.wait_until(function()
			return s.prompt == nil and s.search_query == "" and #s.rows == 2
		end, 2000)
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["ui edge: open() with nonexistent path and layout switch preserves active session"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { ["a.lua"] = "a" })
		local s = sap.open({ path = dir, kind = "sidebar", position = "left" })
		local res = sap.open({ path = dir .. "/no_such_dir", position = "right" })
		expect.equality(res, nil)
		expect.equality(sap.current(), s)
		expect.equality(s.closed, false)
		expect.equality(s.position, "left")
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["ui edge: position switch preserves tab when sidebar is sole window in tab"] = function()
	local dir = H.create_tmpdir()
	local tab2
	local ok, err = pcall(function()
		H.populate(dir, { ["a.lua"] = "a" })
		vim.cmd("tabnew")
		tab2 = vim.api.nvim_get_current_tabpage()
		local orig_win_tab2 = vim.api.nvim_get_current_win()
		local s = sap.open({ path = dir, kind = "sidebar", position = "left" })
		vim.api.nvim_win_close(orig_win_tab2, true)

		local switched = sap.open({ position = "right" })
		expect.equality(vim.api.nvim_get_current_tabpage(), tab2)
		expect.equality(switched.position, "right")
		expect.equality(vim.api.nvim_win_is_valid(switched.win), true)

		-- 右配置へ切り替わっているので、ファイルを開くとサイドバーの左側へスプリットされる
		local node = switched.tree.by_path[switched.root_path .. "/a.lua"]
		switched:open_file(node)
		local opened_win = vim.api.nvim_get_current_win()
		expect.equality(
			vim.api.nvim_win_get_position(opened_win)[2] < vim.api.nvim_win_get_position(switched.win)[2],
			true
		)
	end)
	sap.close()
	if tab2 and vim.api.nvim_tabpage_is_valid(tab2) and #vim.api.nvim_list_tabpages() > 1 then
		pcall(vim.cmd, "tabclose")
	end
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

return T
