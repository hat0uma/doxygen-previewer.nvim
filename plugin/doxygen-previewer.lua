vim.api.nvim_create_user_command("DoxygenOpen", function()
  require("doxygen-previewer.commands").open()
end, { desc = "Open Doxygen preview" })

vim.api.nvim_create_user_command("DoxygenUpdate", function()
  require("doxygen-previewer.commands").update()
end, { desc = "Update Doxygen preview" })

vim.api.nvim_create_user_command("DoxygenStop", function()
  require("doxygen-previewer.commands").stop()
end, { desc = "Stop Doxygen preview" })

vim.api.nvim_create_user_command("DoxygenLog", function()
  require("doxygen-previewer.commands").log()
end, { desc = "Open Doxygen previewer log" })

vim.api.nvim_create_user_command("DoxygenTempDoxyfileOpen", function()
  require("doxygen-previewer.commands").open_temp_doxyfile()
end, { desc = "Open temporary Doxyfile" })

vim.api.nvim_create_user_command("DoxygenQuickfix", function()
  require("doxygen-previewer.commands").quickfix()
end, { desc = "Open Doxygen warnings in quickfix list" })
