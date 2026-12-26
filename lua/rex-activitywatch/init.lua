-- Amber / standard Lua module loader for rex-activitywatch
local src = debug.getinfo(1, "S").source:gsub("^@", "")
local root_dir = src:match("(.*)[/\\]lua[/\\]rex%-activitywatch")
if root_dir then
  local fn = assert(loadfile(root_dir .. "/init.lua"))
  return fn()
end
return require("init")
