local MiniTest = require("mini.test")
local expect = MiniTest.expect
local H = require("tests.helpers")

local executor = require("sap.fs.executor")

local T = MiniTest.new_set()

T["lsp.sync_open_buffers: renamed unmodified buffer can be written with :w without E13"] = function()
	local dir = H.create_tmpdir()
	local real_dir = (vim.uv or vim.loop).fs_realpath(dir) or dir
	local fbuf
	local ok, err = pcall(function()
		H.populate(real_dir, { ["a.lua"] = "line1\n" })
		vim.cmd("edit " .. vim.fn.fnameescape(real_dir .. "/a.lua"))
		fbuf = vim.api.nvim_get_current_buf()

		local ex_ok, errs = executor.execute({
			{
				type = "rename",
				src_path = real_dir .. "/a.lua",
				orig_src_path = real_dir .. "/a.lua",
				dst_path = real_dir .. "/b.lua",
				is_dir = false,
			},
		}, { delete_to_trash = false, lsp_rename = false })
		expect.equality(ex_ok, true)
		expect.equality(errs, {})
		expect.equality(vim.api.nvim_buf_get_name(fbuf), real_dir .. "/b.lua")

		vim.api.nvim_buf_set_lines(fbuf, 0, -1, false, { "line1", "line2" })
		vim.cmd("write")
		expect.equality(H.read_file(real_dir .. "/b.lua"), "line1\nline2\n")
	end)
	if fbuf and vim.api.nvim_buf_is_valid(fbuf) then
		pcall(vim.api.nvim_buf_delete, fbuf, { force = true })
	end
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["lsp.sync_open_buffers: renamed modified buffer preserves unsaved edits and writes without E13"] = function()
	local dir = H.create_tmpdir()
	local real_dir = (vim.uv or vim.loop).fs_realpath(dir) or dir
	local fbuf
	local ok, err = pcall(function()
		H.populate(real_dir, { ["a.lua"] = "disk_v1\n" })
		vim.cmd("edit " .. vim.fn.fnameescape(real_dir .. "/a.lua"))
		fbuf = vim.api.nvim_get_current_buf()
		vim.api.nvim_buf_set_lines(fbuf, 0, -1, false, { "unsaved_v2" })

		local ex_ok, errs = executor.execute({
			{
				type = "rename",
				src_path = real_dir .. "/a.lua",
				orig_src_path = real_dir .. "/a.lua",
				dst_path = real_dir .. "/b.lua",
				is_dir = false,
			},
		}, { delete_to_trash = false, lsp_rename = false })
		expect.equality(ex_ok, true)
		expect.equality(errs, {})
		-- リネーム時点では未保存編集をディスクに勝手書き出しせず、modified=true と内容を維持する
		expect.equality(H.read_file(real_dir .. "/b.lua"), "disk_v1\n")
		expect.equality(vim.api.nvim_get_option_value("modified", { buf = fbuf }), true)
		expect.equality(vim.api.nvim_buf_get_lines(fbuf, 0, -1, false), { "unsaved_v2" })

		vim.cmd("write")
		expect.equality(H.read_file(real_dir .. "/b.lua"), "unsaved_v2\n")
	end)
	if fbuf and vim.api.nvim_buf_is_valid(fbuf) then
		pcall(vim.api.nvim_buf_delete, fbuf, { force = true })
	end
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["lsp.sync_open_buffers: removes stale hidden buffer at target path without E95 or temp name leak"] = function()
	local dir = H.create_tmpdir()
	local real_dir = (vim.uv or vim.loop).fs_realpath(dir) or dir
	local a_buf, b_buf
	local ok, err = pcall(function()
		H.populate(real_dir, { ["a.lua"] = "aaa\n", ["b.lua"] = "bbb\n" })
		vim.cmd("edit " .. vim.fn.fnameescape(real_dir .. "/b.lua"))
		b_buf = vim.api.nvim_get_current_buf()
		vim.cmd("edit " .. vim.fn.fnameescape(real_dir .. "/a.lua"))
		a_buf = vim.api.nvim_get_current_buf()

		os.remove(real_dir .. "/b.lua")
		local ex_ok, errs = executor.execute({
			{
				type = "rename",
				src_path = real_dir .. "/a.lua",
				orig_src_path = real_dir .. "/a.lua",
				dst_path = real_dir .. "/b.lua",
				is_dir = false,
			},
		}, { delete_to_trash = false, lsp_rename = false })
		expect.equality(ex_ok, true)
		expect.equality(errs, {})
		expect.equality(vim.api.nvim_buf_get_name(a_buf), real_dir .. "/b.lua")
		expect.equality(vim.api.nvim_buf_is_valid(b_buf), false)

		vim.api.nvim_buf_set_lines(a_buf, 0, -1, false, { "aaa_updated" })
		vim.cmd("write")
		expect.equality(H.read_file(real_dir .. "/b.lua"), "aaa_updated\n")
	end)
	if a_buf and vim.api.nvim_buf_is_valid(a_buf) then
		pcall(vim.api.nvim_buf_delete, a_buf, { force = true })
	end
	if b_buf and vim.api.nvim_buf_is_valid(b_buf) then
		pcall(vim.api.nvim_buf_delete, b_buf, { force = true })
	end
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

T["lsp.sync_open_buffers: preserves active modified holder buffer and never leaks __sap_buf_tmp name"] = function()
	local dir = H.create_tmpdir()
	local real_dir = (vim.uv or vim.loop).fs_realpath(dir) or dir
	local a_buf, b_buf
	local ok, err = pcall(function()
		H.populate(real_dir, { ["a.lua"] = "aaa\n", ["b.lua"] = "bbb\n" })
		vim.cmd("edit " .. vim.fn.fnameescape(real_dir .. "/b.lua"))
		b_buf = vim.api.nvim_get_current_buf()
		vim.api.nvim_buf_set_lines(b_buf, 0, -1, false, { "unsaved_b" })
		vim.cmd("vsplit " .. vim.fn.fnameescape(real_dir .. "/a.lua"))
		a_buf = vim.api.nvim_get_current_buf()

		os.remove(real_dir .. "/b.lua")
		local ex_ok, errs = executor.execute({
			{
				type = "rename",
				src_path = real_dir .. "/a.lua",
				orig_src_path = real_dir .. "/a.lua",
				dst_path = real_dir .. "/b.lua",
				is_dir = false,
			},
		}, { delete_to_trash = false, lsp_rename = false })
		-- 未保存の別バッファ b_buf は保護しつつ、a_buf に一時名が残らないことを保証する
		expect.equality(ex_ok, false)
		expect.equality(#errs > 0, true)
		expect.equality(vim.api.nvim_buf_is_valid(b_buf), true)
		expect.equality(vim.api.nvim_buf_get_name(a_buf):find("__sap_buf_tmp_", 1, true), nil)
	end)
	if a_buf and vim.api.nvim_buf_is_valid(a_buf) then
		pcall(vim.api.nvim_buf_delete, a_buf, { force = true })
	end
	if b_buf and vim.api.nvim_buf_is_valid(b_buf) then
		pcall(vim.api.nvim_buf_delete, b_buf, { force = true })
	end
	H.rm_rf(dir)
	if not ok then
		error(err)
	end
end

return T
