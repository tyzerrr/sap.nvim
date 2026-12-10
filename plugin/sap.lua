if vim.g.loaded_sap_nvim == 1 then
	return
end
vim.g.loaded_sap_nvim = 1

local SAP_FLAGS = { "--sidebar", "--float", "--replace", "--left", "--right", "--toggle" }

vim.api.nvim_create_user_command("Sap", function(cmd_opts)
	local sap = require("sap")
	local path = nil
	local kind = nil
	local position = nil
	local do_toggle = false

	for _, arg in ipairs(cmd_opts.fargs) do
		if arg == "--float" then
			kind = "float"
		elseif arg == "--sidebar" then
			kind = "sidebar"
		elseif arg == "--replace" then
			kind = "replace"
		elseif arg == "--left" then
			position = "left"
		elseif arg == "--right" then
			position = "right"
		elseif arg == "--toggle" then
			do_toggle = true
		else
			path = vim.fn.fnamemodify(arg, ":p")
		end
	end

	-- --left / --right はサイドバー配置の明示指定なので、kind 未指定時は sidebar として開く。
	if position and not kind then
		kind = "sidebar"
	end

	local opts = { path = path, kind = kind, position = position }
	if do_toggle then
		sap.toggle(opts)
	else
		sap.open(opts)
	end
end, {
	nargs = "*",
	complete = function(arg_lead)
		if vim.startswith(arg_lead, "-") then
			return vim.tbl_filter(function(flag)
				return vim.startswith(flag, arg_lead)
			end, SAP_FLAGS)
		end
		return vim.fn.getcompletion(arg_lead, "dir")
	end,
	desc = "Open sap.nvim editable tree file explorer",
})
