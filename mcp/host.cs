using System;
using System.IO;
using System.Runtime.InteropServices;

static class Host
{
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    static extern bool SetDllDirectory(string path);

    [DllImport("lua51.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr luaL_newstate();

    [DllImport("lua51.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern void luaL_openlibs(IntPtr state);

    [DllImport("lua51.dll", CallingConvention = CallingConvention.Cdecl, CharSet = CharSet.Ansi)]
    static extern int luaL_loadfile(IntPtr state, string path);

    [DllImport("lua51.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern int lua_pcall(IntPtr state, int argumentCount, int resultCount, int errorHandler);

    [DllImport("lua51.dll", CallingConvention = CallingConvention.Cdecl)]
    static extern IntPtr lua_tolstring(IntPtr state, int index, IntPtr length);

    static int Main()
    {
        string serverFolder = AppDomain.CurrentDomain.BaseDirectory.TrimEnd('\\');
        string installFolder = Path.GetDirectoryName(serverFolder);
        Directory.SetCurrentDirectory(installFolder);
        SetDllDirectory(installFolder);

        IntPtr state = luaL_newstate();
        luaL_openlibs(state);
        bool hasFailed = luaL_loadfile(state, "mcp\\pob-mcp.lua") != 0 || lua_pcall(state, 0, 0, 0) != 0;
        if (hasFailed)
        {
            Console.Error.WriteLine(Marshal.PtrToStringAnsi(lua_tolstring(state, -1, IntPtr.Zero)));
            return 1;
        }
        return 0;
    }
}
