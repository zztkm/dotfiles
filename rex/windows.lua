-- Rex settings for Windows servers, loaded after the shared keybindings.
-- Merge Windows-specific Lua settings here; keep shared bindings in keys.lua.
-- PowerShell profiles and Rex server startup flags are managed separately.

-- Forward Ctrl+D even on clients that use it for Split Right.
rex.bind("ctrl+d", "pane.send_key", { key = "ctrl+d" })

-- Windows Terminal (settings.json)
rex.bind("ctrl+shift+f", "client.find.open")
rex.bind("ctrl+c", "pane.copy")
-- Ctrl+V was unbound: forward it to the program instead of pasting.
rex.bind("ctrl+v", "pane.send_key", { key = "ctrl+v" })
