# Package
version       = "0.1.0"
author        = "Helge Sverre"
description   = "Minimal AI coding agent (nim implementation)"
license       = "MIT"
srcDir        = "src"
bin           = @["tinyagent"]

# Dependencies
requires "nim >= 2.2.0"
# Stdlib-only at runtime. std/httpclient + std/streams cover HTTP/SSE,
# std/json parses everything, std/osproc drives grep, posix_spawn
# + std/posix drive the bash tool and SIGINT. No external nimble packages needed.
