if vim.g.loaded_sap_nvim == 1 then
	return
end
vim.g.loaded_sap_nvim = 1

vim.api.nvim_create_user_command("Sap", function(cmd_opts)
	local sap = require("sap")
	local path = nil
	local kind = nil
	local do_toggle = false

	for _, arg in ipairs(cmd_opts.fargs) do
		if arg == "--float" then
			kind = "float"
		elseif arg == "--sidebar" then
			kind = "sidebar"
		elseif arg == "--replace" then
			kind = "replace"
		elseif arg == "--toggle" then
			do_toggle = true
		else
			path = vim.fn.fnamemodify(arg, ":p")
		end
	end

	local opts = { path = path, kind = kind }
	if do_toggle then
		sap.toggle(opts)
	else
		sap.open(opts)
	end
end, {
	nargs = "*",
	complete = "dir",
	desc = "Open sap.nvim editable tree file explorer",
})
