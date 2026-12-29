using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace Mimpli.Windows.Terminal;

internal static class ConsoleNative
{
    private const string Kernel = "kernel32.dll";
    private const string NtDll = "ntdll.dll";
    private const string User = "user32.dll";

    internal const uint SuspendedWithAttributes = 0x00080004;
    internal const uint UnicodeEnvironment = 0x00000400;
    internal const uint StartfUseStdHandles = 0x00000100;
    internal const int JobExtendedLimits = 9;
    internal const uint KillOnJobClose = 0x2000;
    internal static readonly nint PseudoconsoleAttribute = 0x00020016;

    internal const uint TH32CS_SNAPPROCESS = 0x00000002;
    internal static readonly nint INVALID_HANDLE_VALUE = -1;
    internal const uint PROCESS_QUERY_INFORMATION = 0x0400;
    internal const uint PROCESS_VM_READ = 0x0010;
    internal const uint MAPVK_VK_TO_VSC = 0;
    internal const uint MAPVK_VK_TO_CHAR = 2;

    [StructLayout(LayoutKind.Sequential)]
    internal readonly record struct Coord(short Columns, short Rows);

    [StructLayout(LayoutKind.Sequential)]
    internal struct StartupInfo
    {
        internal int Size;
        internal nint Reserved, Desktop, Title;
        internal uint X, Y, WindowWidth, WindowHeight, BufferWidth, BufferHeight, Fill, Flags;
        internal ushort ShowWindow, ReservedBytes;
        internal nint Data, Input, Output, Error;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct StartupInfoEx
    {
        internal StartupInfo Startup;
        internal nint Attributes;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct ProcessInfo
    {
        internal nint Process, Thread;
        internal uint ProcessId, ThreadId;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct BasicLimits
    {
        internal long ProcessTime, JobTime;
        internal uint Flags;
        internal nuint MinWorkingSet, MaxWorkingSet;
        internal uint ProcessLimit;
        internal nuint Affinity;
        internal uint Priority, Scheduling;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct IoCounters
    {
        internal ulong ReadOps, WriteOps, OtherOps, ReadBytes, WriteBytes, OtherBytes;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct ExtendedLimits
    {
        internal BasicLimits Basic;
        internal IoCounters Io;
        internal nuint ProcessMemory, JobMemory, PeakProcessMemory, PeakJobMemory;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    internal struct ProcessEntry32W
    {
        internal uint Size;
        internal uint Usage;
        internal uint ProcessId;
        internal nint DefaultHeapId;
        internal uint ModuleId;
        internal uint Threads;
        internal uint ParentProcessId;
        internal int PriClassBase;
        internal uint Flags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
        internal string ExeFile;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct ProcessBasicInformation
    {
        internal nint ExitStatus;
        internal nint PebBaseAddress;
        internal nint AffinityMask;
        internal nint BasePriority;
        internal nuint UniqueProcessId;
        internal nuint InheritedFromUniqueProcessId;
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct UnicodeString64
    {
        internal ushort Length;
        internal ushort MaximumLength;
        internal uint Padding;
        internal nint Buffer;
    }

    [DllImport(Kernel, SetLastError = true)]
    internal static extern bool CreatePipe(out SafeFileHandle input, out SafeFileHandle output, nint security, int size);

    [DllImport(Kernel)]
    internal static extern int CreatePseudoConsole(Coord size, SafeFileHandle input, SafeFileHandle output, uint flags, out nint console);

    [DllImport(Kernel)]
    internal static extern int ResizePseudoConsole(nint console, Coord size);

    [DllImport(Kernel)]
    internal static extern void ClosePseudoConsole(nint console);

    [DllImport(Kernel, SetLastError = true)]
    internal static extern bool InitializeProcThreadAttributeList(nint attributes, int count, uint flags, ref nuint size);

    [DllImport(Kernel, SetLastError = true)]
    internal static extern bool UpdateProcThreadAttribute(nint attributes, uint flags, nint key, nint value, nuint size,
        nint previousValue, nint returnSize);

    [DllImport(Kernel)]
    internal static extern void DeleteProcThreadAttributeList(nint attributes);

    [DllImport(Kernel, EntryPoint = "CreateProcessW", SetLastError = true, CharSet = CharSet.Unicode)]
    internal static extern bool CreateProcess(string executable, StringBuilder command, nint processSecurity,
        nint threadSecurity, bool inheritHandles, uint flags, nint environment, string? directory,
        ref StartupInfoEx startup, out ProcessInfo process);

    [DllImport(Kernel, EntryPoint = "CreateJobObjectW", SetLastError = true, CharSet = CharSet.Unicode)]
    internal static extern SafeFileHandle CreateJobObject(nint security, string? name);

    [DllImport(Kernel, SetLastError = true)]
    internal static extern bool SetInformationJobObject(SafeFileHandle job, int kind, ref ExtendedLimits limits, int length);

    [DllImport(Kernel, SetLastError = true)]
    internal static extern bool AssignProcessToJobObject(SafeFileHandle job, SafeWaitHandle process);

    [DllImport(Kernel, SetLastError = true)]
    internal static extern uint ResumeThread(SafeWaitHandle thread);

    [DllImport(Kernel, SetLastError = true)]
    internal static extern bool TerminateProcess(SafeWaitHandle process, uint exitCode);

    [DllImport(Kernel, SetLastError = true)]
    internal static extern bool GetExitCodeProcess(SafeWaitHandle process, out uint exitCode);

    [DllImport(Kernel, SetLastError = true)]
    internal static extern nint CreateToolhelp32Snapshot(uint flags, uint processId);

    [DllImport(Kernel, EntryPoint = "Process32FirstW", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool Process32First(nint snapshot, ref ProcessEntry32W entry);

    [DllImport(Kernel, EntryPoint = "Process32NextW", CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool Process32Next(nint snapshot, ref ProcessEntry32W entry);

    [DllImport(Kernel, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool CloseHandle(nint handle);

    [DllImport(Kernel, SetLastError = true)]
    internal static extern nint OpenProcess(uint desiredAccess, [MarshalAs(UnmanagedType.Bool)] bool inheritHandle, int processId);

    [DllImport(Kernel, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    internal static extern bool ReadProcessMemory(nint process, nint baseAddress, [Out] byte[] buffer, nint size, out nint bytesRead);

    [DllImport(NtDll)]
    internal static extern int NtQueryInformationProcess(nint processHandle, int processInformationClass,
        out ProcessBasicInformation processInformation, int processInformationLength, out int returnLength);

    [DllImport(User)]
    internal static extern nint GetKeyboardLayout(uint threadId);

    [DllImport(User)]
    internal static extern uint MapVirtualKeyExW(uint code, uint mapType, nint hkl);

    [DllImport(User, CharSet = CharSet.Unicode)]
    internal static extern int ToUnicodeEx(uint virtualKey, uint scanCode, byte[] keyState,
        [Out, MarshalAs(UnmanagedType.LPWStr)] StringBuilder receivingBuffer, int bufferSize, uint flags, nint hkl);
}
