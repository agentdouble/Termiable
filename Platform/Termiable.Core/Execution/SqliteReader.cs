using System.IO;
using System.Runtime.InteropServices;
using System.Text;

namespace Termiable.Core.Execution;

/// <summary>
/// Cross-platform read-only SQLite3 reader resolving winsqlite3.dll (Windows), libsqlite3.so.0 (Linux),
/// or libsqlite3.dylib (macOS) via NativeLibrary without external NuGet packages.
/// </summary>
public sealed unsafe class SqliteReader : IDisposable
{
    private const int SQLITE_OK = 0;
    private const int SQLITE_ROW = 100;
    private const int SQLITE_OPEN_READONLY = 0x00000001;
    private const int SQLITE_OPEN_NOMUTEX = 0x00008000;

    static SqliteReader()
    {
        NativeLibrary.SetDllImportResolver(typeof(SqliteReader).Assembly, ResolveLibrary);
    }

    public static void EnsureResolverRegistered()
    {
        // Invoking this method guarantees the static constructor has run.
    }

    private static nint ResolveLibrary(string libraryName, System.Reflection.Assembly assembly, DllImportSearchPath? searchPath)
    {
        if (libraryName == "MimpliTerminalNative")
        {
            if (Environment.GetEnvironmentVariable("MIMPLI_TERMINAL_LIBRARY") is { Length: > 0 } customEngine &&
                NativeLibrary.TryLoad(customEngine, out var engineHandle))
            {
                return engineHandle;
            }

            string[] nativeNames = OperatingSystem.IsWindows()
                ? ["MimpliTerminalNative.dll"]
                : OperatingSystem.IsMacOS()
                    ? ["libMimpliTerminalNative.dylib"]
                    : ["libMimpliTerminalNative.so"];
            var baseDir = AppContext.BaseDirectory;
            foreach (var name in nativeNames)
            {
                var candidatePath = Path.Combine(baseDir, name);
                if (File.Exists(candidatePath) && NativeLibrary.TryLoad(candidatePath, out var baseHandle))
                    return baseHandle;
                if (NativeLibrary.TryLoad(name, assembly, searchPath, out var stdHandle))
                    return stdHandle;
            }
            return 0;
        }

        if (libraryName != "sqlite3_native")
            return 0;

        string[] candidates = OperatingSystem.IsWindows()
            ? ["winsqlite3.dll", "sqlite3.dll"]
            : OperatingSystem.IsMacOS()
                ? ["/usr/lib/libsqlite3.dylib", "libsqlite3.dylib"]
                : ["libsqlite3.so.0", "libsqlite3.so", "/usr/lib/x86_64-linux-gnu/libsqlite3.so.0", "/usr/lib/aarch64-linux-gnu/libsqlite3.so.0"];

        foreach (var candidate in candidates)
        {
            if (NativeLibrary.TryLoad(candidate, assembly, searchPath, out var handle))
                return handle;
        }
        return 0;
    }

    private nint db;

    private SqliteReader(nint db) => this.db = db;

    public static SqliteReader? TryOpen(string filePath)
    {
        if (string.IsNullOrWhiteSpace(filePath) || !File.Exists(filePath))
            return null;
        try
        {
            var utf8 = NullTerminatedUtf8(filePath);
            nint handle = 0;
            fixed (byte* ptr = utf8)
            {
                var rc = Native.OpenV2(ptr, &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, null);
                if (rc != SQLITE_OK || handle == 0)
                {
                    if (handle != 0) _ = Native.Close(handle);
                    return null;
                }
            }
            _ = Native.BusyTimeout(handle, 1500);
            return new SqliteReader(handle);
        }
        catch (DllNotFoundException)
        {
            return null;
        }
    }

    public List<T> Query<T>(string sql, Func<SqliteRow, T> map, params (int Index, object? Value)[] parameters)
    {
        ObjectDisposedException.ThrowIf(db == 0, this);
        var results = new List<T>();
        var sqlUtf8 = NullTerminatedUtf8(sql);
        nint stmt = 0;
        fixed (byte* sqlPtr = sqlUtf8)
        {
            if (Native.PrepareV2(db, sqlPtr, -1, &stmt, null) != SQLITE_OK || stmt == 0)
                return results;
        }
        try
        {
            foreach (var (index, value) in parameters)
            {
                switch (value)
                {
                    case null:
                        break;
                    case int i:
                        _ = Native.BindInt64(stmt, index, i);
                        break;
                    case long l:
                        _ = Native.BindInt64(stmt, index, l);
                        break;
                    case string s:
                        var textBytes = Encoding.UTF8.GetBytes(s);
                        fixed (byte* textPtr = textBytes)
                            _ = Native.BindText(stmt, index, textPtr, textBytes.Length, (nint)(-1)); // SQLITE_TRANSIENT
                        break;
                }
            }
            var row = new SqliteRow(stmt);
            while (Native.Step(stmt) == SQLITE_ROW)
                results.Add(map(row));
        }
        finally
        {
            _ = Native.FinalizeStmt(stmt);
        }
        return results;
    }

    public void Dispose()
    {
        var current = Interlocked.Exchange(ref db, 0);
        if (current != 0)
            _ = Native.Close(current);
    }

    private static byte[] NullTerminatedUtf8(string text)
    {
        var len = Encoding.UTF8.GetByteCount(text);
        var buf = new byte[len + 1];
        Encoding.UTF8.GetBytes(text, buf);
        return buf;
    }

    public readonly struct SqliteRow(nint stmt)
    {
        public string? GetString(int column)
        {
            var ptr = Native.ColumnText(stmt, column);
            if (ptr == null) return null;
            var len = Native.ColumnBytes(stmt, column);
            return len <= 0 ? "" : Encoding.UTF8.GetString(ptr, len);
        }

        public long GetInt64(int column) => Native.ColumnInt64(stmt, column);
        public double GetDouble(int column) => Native.ColumnDouble(stmt, column);
    }

    private static class Native
    {
        private const string Lib = "sqlite3_native";

        [DllImport(Lib, EntryPoint = "sqlite3_open_v2", CallingConvention = CallingConvention.Cdecl)]
        internal static extern int OpenV2(byte* filename, nint* ppDb, int flags, byte* zVfs);

        [DllImport(Lib, EntryPoint = "sqlite3_close_v2", CallingConvention = CallingConvention.Cdecl)]
        internal static extern int Close(nint db);

        [DllImport(Lib, EntryPoint = "sqlite3_busy_timeout", CallingConvention = CallingConvention.Cdecl)]
        internal static extern int BusyTimeout(nint db, int ms);

        [DllImport(Lib, EntryPoint = "sqlite3_prepare_v2", CallingConvention = CallingConvention.Cdecl)]
        internal static extern int PrepareV2(nint db, byte* zSql, int nByte, nint* ppStmt, byte** pzTail);

        [DllImport(Lib, EntryPoint = "sqlite3_bind_text", CallingConvention = CallingConvention.Cdecl)]
        internal static extern int BindText(nint stmt, int index, byte* value, int length, nint destructor);

        [DllImport(Lib, EntryPoint = "sqlite3_bind_int64", CallingConvention = CallingConvention.Cdecl)]
        internal static extern int BindInt64(nint stmt, int index, long value);

        [DllImport(Lib, EntryPoint = "sqlite3_step", CallingConvention = CallingConvention.Cdecl)]
        internal static extern int Step(nint stmt);

        [DllImport(Lib, EntryPoint = "sqlite3_column_text", CallingConvention = CallingConvention.Cdecl)]
        internal static extern byte* ColumnText(nint stmt, int iCol);

        [DllImport(Lib, EntryPoint = "sqlite3_column_bytes", CallingConvention = CallingConvention.Cdecl)]
        internal static extern int ColumnBytes(nint stmt, int iCol);

        [DllImport(Lib, EntryPoint = "sqlite3_column_int64", CallingConvention = CallingConvention.Cdecl)]
        internal static extern long ColumnInt64(nint stmt, int iCol);

        [DllImport(Lib, EntryPoint = "sqlite3_column_double", CallingConvention = CallingConvention.Cdecl)]
        internal static extern double ColumnDouble(nint stmt, int iCol);

        [DllImport(Lib, EntryPoint = "sqlite3_finalize", CallingConvention = CallingConvention.Cdecl)]
        internal static extern int FinalizeStmt(nint stmt);
    }
}
