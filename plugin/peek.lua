local group = vim.api.nvim_create_augroup("nvim-peek", { clear = true })

vim.api.nvim_create_autocmd("LspAttach", {
        group = group,
        callback = function(args)
                local client = vim.lsp.get_client_by_id(args.data.client_id)
                require("peek").on_attach(client, args.buf)
        end,
})
