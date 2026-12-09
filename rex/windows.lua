-- Rex settings for Windows servers, loaded after the shared keybindings.
-- Merge Windows-specific Lua settings here; keep shared bindings in keys.lua.
-- PowerShell profiles and Rex server startup flags are managed separately.

-- Let the foreground program handle Ctrl+D instead of splitting right.
rex.unbind("ctrl+d", "pane.split.right")

-- Let winzsh handle Ctrl+] for the ghq repository picker.
rex.unbind("ctrl+]", "pane.focus_next")
