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

T["save lifecycle: :wq commits rename and closes sap window cleanly"] = function()
	local dir = H.create_tmpdir()
	local child = MiniTest.new_child_neovim()
	local ok, err = pcall(function()
		H.populate(dir, { ["a.lua"] = "hello" })
		child.start({ "-u", "scripts/minimal_init.lua" })
		local res = child.lua(
			[[
			local sap = require("sap")
			sap.setup({
				fs = { delete_to_trash = false, confirm = "never", lsp_rename = false },
				status = { watch = false, git = false },
			})
			local s = sap.open({ path = ..., kind = "sidebar" })
			local lines = vim.api.nvim_buf_get_lines(s.buf, 0, -1, false)
			lines[1] = lines[1]:gsub("a%.lua$", "b.lua")
			vim.api.nvim_buf_set_lines(s.buf, 0, -1, false, lines)
			vim.api.nvim_set_current_win(s.win)
			vim.cmd("wq")
			return { win_valid = vim.api.nvim_win_is_valid(s.win) }
		]],
			{ dir }
		)
		expect.equality(res.win_valid, false)
		expect.equality(H.exists(dir .. "/b.lua"), true)
		expect.equality(H.exists(dir .. "/a.lua"), false)
	end)
	child.stop()
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["save lifecycle: :wa saves normal buffer and clears sap buffer modified flag"] = function()
	local dir = H.create_tmpdir()
	local child = MiniTest.new_child_neovim()
	local ok, err = pcall(function()
		H.populate(dir, { ["a.lua"] = "a\n", ["b.lua"] = "b\n" })
		child.start({ "-u", "scripts/minimal_init.lua" })
		local res = child.lua(
			[[
			local dir = ...
			local sap = require("sap")
			sap.setup({
				fs = { delete_to_trash = false, confirm = "never", lsp_rename = false },
				status = { watch = false, git = false },
			})
			vim.cmd("edit " .. vim.fn.fnameescape(dir .. "/a.lua"))
			local fbuf = vim.api.nvim_get_current_buf()
			vim.api.nvim_buf_set_lines(fbuf, 0, -1, false, { "a_edited" })
			local s = sap.open({ path = dir, kind = "sidebar" })
			local lines = vim.api.nvim_buf_get_lines(s.buf, 0, -1, false)
			lines[2] = lines[2]:gsub("b%.lua$", "c.lua")
			vim.api.nvim_buf_set_lines(s.buf, 0, -1, false, lines)
			vim.cmd("silent wa")
			return {
				sap_mod = vim.api.nvim_get_option_value("modified", { buf = s.buf }),
				fbuf_mod = vim.api.nvim_get_option_value("modified", { buf = fbuf }),
			}
		]],
			{ dir }
		)
		expect.equality(H.exists(dir .. "/c.lua"), true)
		expect.equality(H.read_file(dir .. "/a.lua"), "a_edited\n")
		expect.equality(res.sap_mod, false)
		expect.equality(res.fbuf_mod, false)
	end)
	child.stop()
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["save lifecycle: undo after expanding directory does not cause phantom deletes"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { src = { ["keep1.lua"] = "1", ["keep2.lua"] = "2" }, ["root.lua"] = "r" })
		local s = sap.open({ path = dir, kind = "sidebar" })
		local src_node = s.tree.by_path[s.root_path .. "/src"]
		s:toggle_dir(src_node)
		H.wait_until(function()
			return src_node.loaded and #s.rows == 4
		end, 3000)

		vim.api.nvim_set_current_win(s.win)
		pcall(vim.cmd, "silent undo")
		local lines = vim.api.nvim_buf_get_lines(s.buf, 0, -1, false)
		local res = diff.compute(s.snapshot, lines, 2)
		expect.equality(#lines, 4)
		expect.equality(#res.deleted_ops, 0)
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["save lifecycle: :e! discards edits and redraws tree instead of emptying buffer"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { ["a.lua"] = "a" })
		local s = sap.open({ path = dir, kind = "sidebar" })
		vim.api.nvim_set_current_win(s.win)
		vim.api.nvim_buf_set_lines(s.buf, 0, -1, false, { "dirty_unsaved.lua" })
		vim.cmd("edit!")

		local lines = vim.api.nvim_buf_get_lines(s.buf, 0, -1, false)
		expect.equality(#lines, 1)
		expect.equality(lines[1]:find("a%.lua$") ~= nil, true)
		expect.equality(vim.api.nvim_get_option_value("modified", { buf = s.buf }), false)
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["save lifecycle: manually reverting text clears modified and unblocks actions"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { ["a.lua"] = "a" })
		local s = sap.open({ path = dir, kind = "sidebar" })
		local orig = vim.api.nvim_buf_get_lines(s.buf, 0, -1, false)
		local edited = { (orig[1]:gsub("a%.lua$", "x.lua")) }
		vim.api.nvim_buf_set_lines(s.buf, 0, -1, false, edited)
		s:schedule_pending_diff()
		H.wait_until(function()
			return s.pending_diff ~= nil and #s.pending_diff.ops == 1
		end, 2000)
		expect.equality(s:has_pending_changes(), true)

		vim.api.nvim_buf_set_lines(s.buf, 0, -1, false, orig)
		s:schedule_pending_diff()
		H.wait_until(function()
			return s.pending_diff ~= nil and #s.pending_diff.ops == 0
		end, 2000)
		expect.equality(s:has_pending_changes(), false)
		expect.equality(vim.api.nvim_get_option_value("modified", { buf = s.buf }), false)
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["save lifecycle: renaming expanded dir preserves expansion and q guards unsaved edits"] = function()
	local dir = H.create_tmpdir()
	local ok, err = pcall(function()
		H.populate(dir, { src = { ["child.lua"] = "c" } })
		local s = sap.open({ path = dir, kind = "sidebar" })
		local src_node = s.tree.by_path[s.root_path .. "/src"]
		s:toggle_dir(src_node)
		H.wait_until(function()
			return src_node.loaded and #s.rows == 2
		end, 3000)

		local lines = vim.api.nvim_buf_get_lines(s.buf, 0, -1, false)
		lines[1] = lines[1]:gsub("src/$", "lib/")
		vim.api.nvim_buf_set_lines(s.buf, 0, -1, false, lines)

		-- 未保存変更がある状態で q を押しても警告のみで閉じない
		vim.api.nvim_set_current_win(s.win)
		vim.api.nvim_feedkeys("q", "tx", false)
		expect.equality(sap.current() ~= nil, true)

		-- :w で確定後は lib/ が展開状態のまま child.lua を表示し続ける
		s:save()
		H.wait_until(function()
			local cur_lines = vim.api.nvim_buf_get_lines(s.buf, 0, -1, false)
			return #cur_lines == 2 and cur_lines[1]:find("lib/$") ~= nil and cur_lines[2]:find("child%.lua$") ~= nil
		end, 3000)

		-- 保存後は q で正常に閉じられる
		vim.api.nvim_feedkeys("q", "tx", false)
		expect.equality(sap.current(), nil)
	end)
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

return T
