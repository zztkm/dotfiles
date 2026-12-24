-- tmux-style shortcuts for Rex.
-- Press Ctrl+B, release it, then press the next key.
-- Existing Rex shortcuts remain available unless they conflict with this prefix.

-- Tabs (tmux windows).
rex.bind("ctrl+b>c", "client.tab.new")
rex.bind("ctrl+b>n", "client.tab.next")
rex.bind("ctrl+b>p", "client.tab.previous")
rex.bind("ctrl+b>,", "client.tab.rename")

-- Rex tabs are numbered from 1, unlike tmux's default base-index of 0.
for index = 1, 9 do
  rex.bind("ctrl+b>" .. index, "client.tab.goto", { index = index })
end

-- Split panes: % on US/JIS; double quote on US (Shift+') or JIS (Shift+2).
-- Both quote positions are enabled, so Shift+2 also splits on a US layout.
rex.bind("ctrl+b>shift+5", "pane.split", { direction = "right" })
rex.bind("ctrl+b>shift+'", "pane.split", { direction = "down" })
rex.bind("ctrl+b>shift+2", "pane.split", { direction = "down" })

-- Move focus between panes.
rex.bind("ctrl+b>left", "pane.focus", { direction = "left" })
rex.bind("ctrl+b>right", "pane.focus", { direction = "right" })
rex.bind("ctrl+b>up", "pane.focus", { direction = "up" })
rex.bind("ctrl+b>down", "pane.focus", { direction = "down" })
rex.bind("ctrl+b>o", "pane.focus_next")

-- Maximize/restore or close the focused pane.
rex.bind("ctrl+b>z", "pane.zoom")
rex.bind("ctrl+b>x", "pane.close")

-- Select a session.
rex.bind("ctrl+b>s", "session.switch")

-- Send a literal Ctrl+B to the foreground program.
rex.bind("ctrl+b>ctrl+b", "pane.send_key", { key = "ctrl+b" })

-- Search ghq repositories in the Rex command palette.
require("ghq")
rex.bind("ctrl+]", "ghq_open")
