# ChatGPT Dot on Mac

In our December 2026 test, Dot ran `awesomux-agent list` on the connected Mac,
but macOS denied access to the local socket (`socket_access_denied`). The same
command listed panes from T3 Code on that Mac. Changing the agent’s awesoMux
permissions won’t resolve a socket denial.

The experimental Dot skill has been retired. For supported local clients,
see [the helper contract](local-agent-api.md).
