-- Pure Lua 5.1 Semver parser and range matcher (modeled on lazy.nvim's semver.lua).
local Util = require("clutch.core.util")

local M = {}

---@class ClutchSemver
---@field major number
---@field minor number
---@field patch number
---@field prerelease? string
---@field build? string
---@field input? string
local Semver = {}

function Semver:__index(key)
  if key == 1 then
    return self.major
  elseif key == 2 then
    return self.minor
  elseif key == 3 then
    return self.patch
  end
  return Semver[key]
end

function Semver:__newindex(key, value)
  if key == 1 then
    self.major = value
  elseif key == 2 then
    self.minor = value
  elseif key == 3 then
    self.patch = value
  else
    rawset(self, key, value)
  end
end

function Semver:__eq(other)
  return self.major == other.major
    and self.minor == other.minor
    and self.patch == other.patch
    and self.prerelease == other.prerelease
end

function Semver:__tostring()
  local ret = table.concat({ self.major, self.minor, self.patch }, ".")
  if self.prerelease then
    ret = ret .. "-" .. self.prerelease
  end
  if self.build then
    ret = ret .. "+" .. self.build
  end
  return ret
end

function Semver:__lt(other)
  if self.major ~= other.major then
    return self.major < other.major
  end
  if self.minor ~= other.minor then
    return self.minor < other.minor
  end
  if self.patch ~= other.patch then
    return self.patch < other.patch
  end
  if self.prerelease and not other.prerelease then
    return true
  end
  if other.prerelease and not self.prerelease then
    return false
  end
  return (self.prerelease or "") < (other.prerelease or "")
end

function Semver:__le(other)
  return self < other or self == other
end

---@param version string|number[]|ClutchSemver
---@return ClutchSemver?
function M.version(version)
  if type(version) == "table" then
    return setmetatable({
      major = version[1] or version.major or 0,
      minor = version[2] or version.minor or 0,
      patch = version[3] or version.patch or 0,
      prerelease = version.prerelease,
      build = version.build,
      input = version.input,
    }, Semver)
  end
  if type(version) ~= "string" then
    return nil
  end
  local major, minor, patch, prerelease, build = version:match("^v?(%d+)%.?(%d*)%.?(%d*)%-?([^+]*)+?(.*)$")
  if major then
    return setmetatable({
      major = tonumber(major),
      minor = minor == "" and 0 or tonumber(minor),
      patch = patch == "" and 0 or tonumber(patch),
      prerelease = prerelease ~= "" and prerelease or nil,
      build = build ~= "" and build or nil,
      input = version,
    }, Semver)
  end
  return nil
end

---@param versions ClutchSemver[]
---@return ClutchSemver?
function M.last(versions)
  local last = versions[1]
  for i = 2, #versions do
    if versions[i] > last then
      last = versions[i]
    end
  end
  return last
end

---@class ClutchSemverRange
---@field from ClutchSemver
---@field to? ClutchSemver
local Range = {}
Range.__index = Range

---@param version string|ClutchSemver|nil
---@return boolean
function Range:matches(version)
  if type(version) == "string" then
    version = M.version(version)
  end
  if not version then
    return false
  end
  if version.prerelease ~= self.from.prerelease then
    return false
  end
  return version >= self.from and (self.to == nil or version < self.to)
end

---@param spec string
---@return ClutchSemverRange?
function M.range(spec)
  if type(spec) ~= "string" then
    return nil
  end
  spec = Util.trim(spec)
  if spec == "*" or spec == "" then
    return setmetatable({ from = M.version("0.0.0") }, Range)
  end

  local hyphen = spec:find(" - ", 1, true)
  if hyphen then
    local a = spec:sub(1, hyphen - 1)
    local b = spec:sub(hyphen + 3)
    local parts = Util.split(b, ".", true)
    local ra = M.range(a)
    local rb = M.range(b)
    if not ra or not rb then
      return nil
    end
    return setmetatable({
      from = ra.from,
      to = #parts == 3 and rb.from or rb.to,
    }, Range)
  end

  local mods, version = spec:lower():match("^([%^=>~]*)(.*)$")
  if not version then
    return nil
  end
  version = version:gsub("%.[%*x]", "")
  local stripped = version:gsub("%-.*", "")
  local parts = Util.split(stripped, ".", true)
  if #parts < 3 and mods == "" then
    mods = "~"
  end

  local semver = M.version(version)
  if not semver then
    return nil
  end

  local from = semver
  local to = M.version({ semver.major, semver.minor, semver.patch })
  -- Never nil for a table.
  ---@cast to -?
  if mods == "" or mods == "=" then
    to.patch = to.patch + 1
  elseif mods == ">" then
    from.patch = from.patch + 1
    to = nil
  elseif mods == ">=" then
    to = nil
  elseif mods == "~" then
    if #parts >= 2 then
      to.minor = to.minor + 1
      to.patch = 0
    else
      to.major = to.major + 1
      to.minor = 0
      to.patch = 0
    end
  elseif mods == "^" then
    if to.major ~= 0 then
      to.major = to.major + 1
      to.minor = 0
      to.patch = 0
    elseif to.minor ~= 0 then
      to.minor = to.minor + 1
      to.patch = 0
    else
      to.patch = to.patch + 1
    end
  end

  return setmetatable({ from = from, to = to }, Range)
end

--- Find the highest tag matching a semver range spec.
---@param spec string
---@param tags string[]
---@return {tag: string, version: ClutchSemver}?
function M.match_tags(spec, tags)
  local range = M.range(spec)
  if not range then
    return nil
  end
  local matched = {}
  for _, tag in ipairs(tags or {}) do
    local v = M.version(tag)
    if v and range:matches(v) then
      matched[#matched + 1] = { tag = tag, version = v }
    end
  end
  if #matched == 0 then
    return nil
  end
  table.sort(matched, function(a, b)
    return a.version < b.version
  end)
  return matched[#matched]
end

return M
