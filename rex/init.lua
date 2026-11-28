-- Shared bindings first, then configuration for the server's OS.
require("keys")

if os.getenv("OS") == "Windows_NT" then
  require("windows")
else
  require("unix")
end
