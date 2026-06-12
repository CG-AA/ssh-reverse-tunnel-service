# Gateway reverse-tunnel port registry (template)

This file is an example. If you operate several clients against one gateway,
keep a registry like this in your fork — each client machine MUST bind a
unique port on the shared gateway. Two clients on the same port collide
silently: the second `-R` bind fails inside an otherwise-healthy ssh session
(`ExitOnForwardFailure=yes` turns that into a visible restart loop). Claim a
port here BEFORE running `install.sh`.

| Port | Machine        | User  | Notes        |
|------|----------------|-------|--------------|
| 2222 | example-host-a | alice | first client |
| 2223 | example-host-b | bob   | build host   |

Next free: 2224. Add a row when you claim one.
