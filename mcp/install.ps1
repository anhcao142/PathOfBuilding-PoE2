$ErrorActionPreference = "Stop"

$serverFolder = $PSScriptRoot
$installFolder = Split-Path $serverFolder -Parent

$neededFiles = @(
	"Launch.lua", "LaunchServer.lua", "manifest.xml", "Data\QueryMods.lua", "lua\dkjson.lua",
	"lua51.dll", "lua-utf8.dll", "lcurl.dll", "libcurl.dll", "socket.dll", "z.dll",
	"mcp\pob-mcp.lua", "mcp\host.cs", "mcp\HeadlessWrapper.lua", "mcp\_SimpleGraphic.def.lua"
)
$missingFiles = @($neededFiles | Where-Object { -not (Test-Path (Join-Path $installFolder $_)) })
if ($missingFiles.Count -gt 0) {
	throw "Missing in ${installFolder}: $($missingFiles -join ', ')"
}

$compiler = Join-Path $env:WINDIR "Microsoft.NET\Framework64\v4.0.30319\csc.exe"
if (-not (Test-Path $compiler)) {
	throw "The 64-bit .NET Framework C# compiler is missing: $compiler"
}

$program = Join-Path $serverFolder "pob-mcp.exe"
& $compiler /nologo /platform:x64 /target:exe "/out:$program" (Join-Path $serverFolder "host.cs")
if ($LASTEXITCODE -ne 0) {
	throw "host.cs did not compile. If pob-mcp.exe is running, stop it and try again"
}

Write-Output "Built $program"
