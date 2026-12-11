std = "lua51"

read_globals = {
  rex = { other_fields = true },
  -- Lua 5.2+ names, each used with its 5.1 fallback: the code also runs under Lua 5.4.
  table = { fields = { "unpack" } },
  package = { fields = { "searchers" } },
}

files["tests/**"] = {
  -- Tests stand in for Rex, and replace `os.remove` and `os.rename` to make file operations fail.
  globals = {
    rex = { other_fields = true },
    os = { fields = { "remove", "rename" } },
  },
  read_globals = { "jit" },
}

-- Type stubs for lua-language-server; never loaded.
exclude_files = {
  "meta/**",
}

-- An empty branch with a comment says why a case in an if/elseif chain does nothing.
ignore = { "542" }

-- Line length is enforced by StyLua (which preserves unbreakable string literals).
max_line_length = false
