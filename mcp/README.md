# PoB MCP server

This folder runs Path of Building (PoE2) without its window, as an MCP server. An AI assistant can load a build, read and compare stats, and search the trade site for upgrades.

One Lua process does everything. It starts Path of Building once, keeps the build loaded, and talks JSON-RPC over stdin and stdout.

## Install on Windows

You need an installed Path of Building (PoE2). The default folder is `%APPDATA%\Path of Building Community (PoE2)`.

1. Create a folder named `mcp` inside the install folder.
2. Copy these files into it:
   - `mcp/pob-mcp.lua`, `mcp/host.cs` and `mcp/install.ps1`
   - `src/HeadlessWrapper.lua` and `src/_SimpleGraphic.def.lua`
3. Run the install script in PowerShell:

   ```powershell
   powershell -ExecutionPolicy Bypass -File "$env:APPDATA\Path of Building Community (PoE2)\mcp\install.ps1"
   ```

The script checks that the needed files are there and builds `pob-mcp.exe` with the C# compiler that comes with Windows. Nothing else is installed.

## Register it

On the same PC:

```
claude mcp add pob -- "C:\Users\<user>\AppData\Roaming\Path of Building Community (PoE2)\mcp\pob-mcp.exe"
```

From another computer, over SSH with a key that needs no password prompt:

```
claude mcp add pob -- ssh -T user@windows-pc '"C:\Users\<user>\AppData\Roaming\Path of Building Community (PoE2)\mcp\pob-mcp.exe"'
```

Keep the inner double quotes, because the path has spaces. If PowerShell is the default SSH shell on the PC, put `& ` in front of them.

## Tools

| Tool | What it does |
| --- | --- |
| `pob_load` | Loads a build from a file on the PC, XML text, a build code or a poe.ninja character. Returns level, class, ascendancy and main stats. |
| `pob_stats` | Returns stats of the loaded build. Can select a skill group and list all groups. |
| `pob_config` | Reads or changes the Configuration options. |
| `pob_compare_items` | Shows how the stats change with each given item in a slot. The build stays as it is. |
| `pob_login` | Starts a login to pathofexile.com and returns the URL to open. |
| `pob_login_status` | Says whether the trade tools are logged in and how the last login ended. |
| `trade_search` | Runs one search on the trade site. Needs a login. |
| `trade_upgrades` | Searches the trade site for upgrades in one slot and tests each item in the build. Needs a login. |

The tools never write to your build files.

## Login

1. Call `pob_login`. It returns a URL.
2. Open the URL in a browser **on the Windows PC**. After you approve, pathofexile.com sends the browser to `localhost`, and the server waits there, on that PC.
3. Call `pob_login_status` to see the result. The server waits 5 minutes for the browser.

The login is stored in `%LOCALAPPDATA%\pob-mcp\Settings.xml`. Treat that file like a password. The desktop program keeps its own login in its own folder, and this server never reads it. To log out, stop the server and delete the file.

Trade searches go through Path of Building's own rate limiter. When the trade site asks for a wait of more than a minute, the tool stops and says how long to wait.

## Run it from the repository

On macOS the server also runs from a clone with LuaJIT 2.1. Login, trade and poe.ninja imports do not work there, because they need the DLLs of the Windows install.

```
cd src
luajit ../mcp/pob-mcp.lua
```

It then keeps its settings in `~/Library/Application Support/pob-mcp/`.
