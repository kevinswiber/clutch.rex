-- What a running operation is doing right now, for whoever is watching.
--
-- Operations call `emit` at their slow steps (clone, fetch, checkout, build). Nothing listens
-- unless a sink is set: `bin/clutch.lua` sets one that prints each step as a line starting with
-- `PREFIX`, which no summary line does. The run viewer (`clutch.watch`) shows those lines as its
-- status line and everything else as the result. A step line says what started; it is never the
-- record of what happened, which is the operation's summary.

---@class ClutchManageProgress
local M = {}

--- What a step line starts with in a run's output.
M.PREFIX = "> "

---@type (fun(verb: string, text: string))?
local sink = nil

--- Send steps to `fn(verb, text)`, or to nobody (nil).
---@param fn? fun(verb: string, text: string)
function M.set(fn)
  sink = fn
end

--- Report a step: `verb` is what is happening ("fetching"), `text` to what ("3 plugins").
--- A sink that raises never fails the operation.
---@param verb string
---@param text any
function M.emit(verb, text)
  if sink then
    pcall(sink, verb, tostring(text))
  end
end

--- "1 plugin" or "3 plugins".
---@param count integer
---@return string
function M.plugins(count)
  return ("%d plugin%s"):format(count, count == 1 and "" or "s")
end

--- The line a step is printed as.
---@param verb string
---@param text string
---@return string
function M.line(verb, text)
  return M.PREFIX .. verb .. " " .. text
end

--- The step a line of a run's output reports, or nil when it is some other line.
---@param line string
---@return string? step "fetching 3 plugins"
function M.parse(line)
  if line:sub(1, #M.PREFIX) == M.PREFIX then
    return line:sub(#M.PREFIX + 1)
  end
  return nil
end

return M
