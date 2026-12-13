local MiniTest = require("mini.test")
local expect = MiniTest.expect
local H = require("tests.helpers")

local sap = require("sap")
local diff = require("sap.buffer.diff")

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

T["edit guard: removing trailing slash on expanded dir keeps children inside dir"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { sub = { ["child.lua"] = "c" } })
		local s = sap.open({ path = dir, kind = "sidebar" })
		local sub_node = s.tree.by_path[s.root_path .. "/sub"]
		s:toggle_dir(sub_node)
		H.wait_until(function()
			return sub_node.loaded and #s.rows == 2
		end, 3000)

		-- 末尾の / をうっかり消しても子ファイルが外に飛び出さない
		local lines = vim.api.nvim_buf_get_lines(s.buf, 0, -1, false)
		lines[1] = lines[1]:gsub("/$", "")
		local res_same = diff.compute(s.snapshot, lines, 2)
		expect.equality(#res_same.errors, 0)
		expect.equality(#res_same.ops, 0)

		-- 末尾 / なしでディレクトリ名変更しても子移動ではなくディレクトリ改名だけになる
		lines[1] = lines[1]:gsub("sub$", "renamed_sub")
		local res_rename = diff.compute(s.snapshot, lines, 2)
		expect.equality(#res_rename.errors, 0)
		expect.equality(#res_rename.ops, 1)
		expect.equality(res_rename.ops[1].type, "rename")
		expect.equality(res_rename.ops[1].dst_path, s.root_path .. "/renamed_sub")
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["edit guard: <BS> at name start, cc, S, and I preserve concealed ID"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { ["alpha.lua"] = "data" })
		local s = sap.open({ path = dir, kind = "sidebar" })
		vim.api.nvim_set_current_win(s.win)

		-- 1. ファイル名先頭で <BS> を押しても /0001 を削らない
		vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("i<BS><Esc>", true, false, true), "tx", false)
		local line_bs = vim.api.nvim_buf_get_lines(s.buf, 0, 1, false)[1]
		expect.equality(line_bs:match("^/%d+ alpha%.lua$") ~= nil, true)

		-- 2. I はファイル名先頭に挿入する
		vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("Ipre_<Esc>", true, false, true), "tx", false)
		local line_I = vim.api.nvim_buf_get_lines(s.buf, 0, 1, false)[1]
		expect.equality(line_I:match("^/%d+ pre_alpha%.lua$") ~= nil, true)

		-- 3. cc は Conceal ID を保持したままファイル名だけ置換する
		vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("ccbeta.lua<Esc>", true, false, true), "tx", false)
		local line_cc = vim.api.nvim_buf_get_lines(s.buf, 0, 1, false)[1]
		expect.equality(line_cc:match("^/%d+ beta%.lua$") ~= nil, true)
		local res_cc = diff.compute(s.snapshot, { line_cc }, 2)
		expect.equality(#res_cc.deleted_ops, 0)
		expect.equality(#res_cc.ops, 1)
		expect.equality(res_cc.ops[1].type, "rename")

		-- 4. S も Conceal ID を保持したままファイル名だけ置換する
		vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("Sgamma.lua<Esc>", true, false, true), "tx", false)
		local line_S = vim.api.nvim_buf_get_lines(s.buf, 0, 1, false)[1]
		expect.equality(line_S:match("^/%d+ gamma%.lua$") ~= nil, true)
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

return T
