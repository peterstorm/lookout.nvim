-- tests/support/display.lua: control characters and float titles, as the safe-display specs read them.
local display = require("support.display")

describe("support.display.has_control", function()
  it("finds every C0 character, DEL and every UTF-8 C1 character", function()
    for b = 0, 31 do
      if b ~= 9 then
        truthy(display.has_control("a" .. string.char(b) .. "b"), "C0 " .. b)
        truthy(display.has_control("a" .. string.char(b) .. "b", { tab = true }), "C0 with tabs allowed " .. b)
      end
    end
    truthy(display.has_control("\127"), "DEL")
    for b = 128, 159 do
      truthy(display.has_control("x\194" .. string.char(b)), "C1 " .. b)
    end
  end)

  it("counts a tab unless tabs are allowed", function()
    truthy(display.has_control("a\tb"))
    truthy(not display.has_control("a\tb", { tab = true }))
    truthy(display.has_control("a\tb", { tab = false }))
  end)

  it("finds none in printable text, UTF-8 beyond C1 included", function()
    for _, s in ipairs({ "", "plain text", "é ü ß", "\194\160nbsp", "日本語", "emoji 🙂", "~!@#" }) do
      truthy(not display.has_control(s), s)
      truthy(not display.has_control(s, { tab = true }), s)
    end
  end)
end)

describe("support.display titles", function()
  it("title_text flattens a title or footer: nil, a string, or chunks", function()
    eq("", display.title_text(nil))
    eq("lookout preview", display.title_text("lookout preview"))
    eq("#142 Refactor auth", display.title_text({ { "#142 ", "Title" }, { "Refactor auth" } }))
    eq("ab", display.title_text({ "a", { "b", "Hl" } }))
    eq("", display.title_text({}))
  end)

  it("win_title and win_footer read a float's title and footer as Neovim answers them", function()
    local buf = vim.api.nvim_create_buf(false, true)
    local win = vim.api.nvim_open_win(buf, false, {
      relative = "editor",
      row = 1,
      col = 1,
      width = 20,
      height = 2,
      border = "single",
      title = " lookout preview ",
      footer = { { "q", "Special" }, { " close" } },
    })
    eq(" lookout preview ", display.win_title(win))
    eq("q close", display.win_footer(win))
    vim.api.nvim_win_close(win, true)
    local plain = vim.api.nvim_open_win(buf, false, { relative = "editor", row = 1, col = 1, width = 5, height = 1 })
    eq("", display.win_title(plain))
    eq("", display.win_footer(plain))
    vim.api.nvim_win_close(plain, true)
    vim.api.nvim_buf_delete(buf, { force = true })
  end)
end)
