-- core/content: a buffer's lines as the content of its file. Pure.
--
-- A buffer always holds a line, so the lines of an empty file and of a file holding one blank line are the
-- same { "" }. Everything that compares, diffs or hashes a buffer as its file reads them here, so one file
-- never gets two blobs: one while its buffer is loaded, another when it is read from disk.
--
--   of_buffer(lines, known)  the buffer's lines as file content, {} for the empty file
--   text(lines)              file content as the text git hashes for its blob

local M = {}

---@param lines string[]
---@return boolean
local function one_blank_line(lines)
  return #lines == 1 and lines[1] == ""
end

---A buffer's lines as file content. { "" } is the empty file, unless the file is known to hold one blank
---line: then the buffer is that file unedited. Content passes through unchanged, so a second call does
---nothing.
---@param lines string[]    the buffer's
---@param known string[]?   the file's content as last read, when it was
---@return string[]
function M.of_buffer(lines, known)
  if one_blank_line(lines) and not (known and one_blank_line(known)) then
    return {}
  end
  return lines
end

---@param lines string[]   file content
---@return string
function M.text(lines)
  return #lines == 0 and "" or table.concat(lines, "\n") .. "\n"
end

return M
