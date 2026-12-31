using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Security.Cryptography;
using System.Threading;
using Microsoft.Win32.SafeHandles;

public class DrPmSnapshot {
    public uint PmVer;
    public bool KnownLayout;
    public float PptLimit;
    public float PptValue;
    public float TctlLimit;
    public float Tctl;
    public float CoreV;
    public float CoreI;
    public float CoreW;
    public float SocV;
    public float SocI;
    public float SocW;
    public float MiscV;
    public float MiscI;
    public float MiscW;
    public float RailSumW;
}

public class DrProbeResult {
    public long CodeName;
    public uint SmuVer;
    public uint Mp1Rsp;
    public uint Mp1Msg;
    public uint PmVer;
}

public static class DragonRangePublicSmu {
    private const uint DEVICE_TYPE = 41394u << 16;
    private const uint IOCTL_LOAD_BINARY = DEVICE_TYPE | (0x821u << 2);
    private const uint IOCTL_EXECUTE_FN  = DEVICE_TYPE | (0x841u << 2);
    private const int  FN_NAME_LEN = 32;

    // Verified from AMD Dragon Range AGESA SSDT (AMD\Vortex__) ALIB(0x01) -> A026 -> A011 -> A018
    private const uint MP1_MSG  = 0x03B10530u;
    private const uint MP1_RSP  = 0x03B1057Cu;
    private const uint MP1_ARG0 = 0x03B109C4u;

    public const string ModuleSha256 = "301D9CA397108E09F31BFBD5AC4C9BB4F352A5DE68532C32DB3BA7DDCDE93450";

    // Native I/O
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern SafeFileHandle CreateFile(
        string lpFileName, uint dwDesiredAccess, uint dwShareMode,
        IntPtr lpSecurityAttributes, uint dwCreationDisposition,
        uint dwFlagsAndAttributes, IntPtr hTemplateFile);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool DeviceIoControl(
        SafeFileHandle hDevice, uint dwIoControlCode,
        byte[] lpInBuffer, uint nInBufferSize,
        byte[] lpOutBuffer, uint nOutBufferSize,
        out uint lpBytesReturned, IntPtr lpOverlapped);

    private static SafeFileHandle OpenAndLoad(string binPath) {
        if (!File.Exists(binPath)) throw new FileNotFoundException("RyzenSMU.bin not found", binPath);
        // Hash and load the same bytes. No handle has been opened if reading fails.
        byte[] bin = File.ReadAllBytes(binPath);
        using (var sha = SHA256.Create()) {
            if (BitConverter.ToString(sha.ComputeHash(bin)).Replace("-", "") != ModuleSha256)
                throw new InvalidDataException("Unexpected RyzenSMU.bin SHA-256. Restore the bundled module.");
        }
        var h = CreateFile(@"\\?\GLOBALROOT\Device\PawnIO", 0xC0000000u, 3u, IntPtr.Zero, 3u, 0u, IntPtr.Zero);
        try {
            if (h.IsInvalid) throw new IOException("Cannot open PawnIO (Win32 error " + Marshal.GetLastWin32Error() + ").");
            uint read;
            if (!DeviceIoControl(h, IOCTL_LOAD_BINARY, bin, (uint)bin.Length, null, 0u, out read, IntPtr.Zero))
                throw new IOException("PawnIO failed to load RyzenSMU.bin (Win32 error " + Marshal.GetLastWin32Error() + ").");
            return h;
        } catch {
            h.Dispose();
            throw;
        }
    }

    private static long[] Exec(SafeFileHandle h, string fn, long[] input, int outCount) {
        byte[] inBuf = new byte[FN_NAME_LEN + input.Length * 8];
        byte[] nb = Encoding.ASCII.GetBytes(fn);
        Buffer.BlockCopy(nb, 0, inBuf, 0, Math.Min(FN_NAME_LEN - 1, nb.Length));
        if (input.Length > 0) Buffer.BlockCopy(input, 0, inBuf, FN_NAME_LEN, input.Length * 8);

        byte[] outBuf = outCount > 0 ? new byte[outCount * 8] : new byte[8];
        uint read;
        if (!DeviceIoControl(h, IOCTL_EXECUTE_FN, inBuf, (uint)inBuf.Length, outBuf, (uint)(outCount * 8), out read, IntPtr.Zero)) {
            int err = Marshal.GetLastWin32Error();
            throw new IOException("PawnIO Exec '" + fn + "' failed (Win32 error " + err + ").");
        }
        if (read < outCount * sizeof(long)) throw new InvalidDataException("Short response from " + fn + ".");
        long[] res = new long[outCount];
        if (outCount > 0 && read > 0) Buffer.BlockCopy(outBuf, 0, res, 0, (int)Math.Min(read, (uint)(outCount * 8)));
        return res;
    }

    // End native I/O
    private static uint ReadSmuReg(SafeFileHandle h, uint addr) {
        return (uint)Exec(h, "ioctl_read_smu_register", new long[] { addr }, 1)[0];
    }

    private static void WriteSmuReg(SafeFileHandle h, uint addr, uint val) {
        Exec(h, "ioctl_write_smu_register", new long[] { addr, val }, 0);
    }

    private static Mutex AcquireMutex(string name) {
        bool created;
        var m = new Mutex(false, name, out created);
        bool locked = false;
        try {
            locked = m.WaitOne(5000);
        } catch (AbandonedMutexException) {
            locked = true;
        } catch { m.Dispose(); throw; }
        if (!locked) { m.Dispose(); throw new TimeoutException("Timed out waiting for mutex " + name); }
        return m;
    }

    public static DrProbeResult Probe(string binPath) {
        using (var m = AcquireMutex(@"Global\Access_PCI")) {
            try {
                using (var h = OpenAndLoad(binPath)) {
                    var r = new DrProbeResult();
                    r.CodeName = Exec(h, "ioctl_get_code_name", new long[0], 1)[0];
                    if (r.CodeName != 28) return r;
                    r.SmuVer   = (uint)Exec(h, "ioctl_get_smu_version", new long[0], 1)[0];
                    if ((r.SmuVer >> 16) != 0x54u) return r;
                    r.Mp1Rsp   = ReadSmuReg(h, MP1_RSP);
                    if (r.Mp1Rsp == 0 || r.Mp1Rsp == 0xFFFFFFFFu) return r;
                    r.Mp1Msg   = ReadSmuReg(h, MP1_MSG);
                    try {
                        long[] pmInfo = Exec(h, "ioctl_resolve_pm_table", new long[0], 2);
                        r.PmVer = (uint)pmInfo[0];
                    } catch {
                        r.PmVer = 0u;
                    }
                    return r;
                }
            } finally { m.ReleaseMutex(); }
        }
    }

    public static uint SendMp1(string binPath, uint msg) {
        // Hard opcode whitelist: ONLY Dragon Range native AC (0x68) and DC (0x69)
        if (msg != 0x68u && msg != 0x69u) {
            throw new ArgumentException("Blocked: Only Dragon Range AC/DC opcodes 0x68 and 0x69 are allowed.");
        }
        using (var m = AcquireMutex(@"Global\Access_PCI")) {
            try {
                using (var h = OpenAndLoad(binPath)) {
                    // Hard silicon gate: ONLY Dragon Range (CodeName == 28) & SMU major 0x54
                    long codeName = Exec(h, "ioctl_get_code_name", new long[0], 1)[0];
                    if (codeName != 28) {
                        throw new InvalidOperationException("Safety Gate Blocked: CPU CodeName=" + codeName + " is NOT Dragon Range (28). Desktop Raphael (16) and other CPUs are strictly blocked.");
                    }
                    uint smuVer = (uint)Exec(h, "ioctl_get_smu_version", new long[0], 1)[0];
                    if ((smuVer >> 16) != 0x54u) {
                        throw new InvalidOperationException(string.Format("Safety Gate Blocked: Unexpected SMU version 0x{0:X8} (expected Dragon Range 0x0054xxxx).", smuVer));
                    }

                    uint rsp = 0;
                    for (int i = 0; i < 4096; i++) {
                        rsp = ReadSmuReg(h, MP1_RSP);
                        if (rsp != 0) break;
                    }
                    if (rsp == 0 || rsp == 0xFFFFFFFFu) {
                        throw new TimeoutException(string.Format("MP1 mailbox not ready before send (RSP=0x{0:X8}).", rsp));
                    }

                    WriteSmuReg(h, MP1_RSP, 0u);
                    for (uint i = 0; i < 6; i++) {
                        WriteSmuReg(h, MP1_ARG0 + 4u * i, 0u);
                    }
                    WriteSmuReg(h, MP1_MSG, msg);

                    rsp = 0;
                    for (int i = 0; i < 4096; i++) {
                        rsp = ReadSmuReg(h, MP1_RSP);
                        if (rsp != 0) break;
                    }
                    return rsp;
                }
            } finally { m.ReleaseMutex(); }
        }
    }

    public static DrPmSnapshot ReadPmTable(string binPath) {
        using (var m = AcquireMutex(@"Global\Access_PCI")) {
            try {
                using (var h = OpenAndLoad(binPath)) {
                    // Refresh may run independently of a mode operation. Check the
                    // local chip ID before asking firmware to transfer a table.
                    if (Exec(h, "ioctl_get_code_name", new long[0], 1)[0] != 28)
                        throw new InvalidOperationException("PM read requires Dragon Range (28).");
                    long[] info = Exec(h, "ioctl_resolve_pm_table", new long[0], 2);
                    uint ver = (uint)info[0];
                    var s = new DrPmSnapshot();
                    s.PmVer = ver;

                    int offSvi3 = -1;
                    if (ver == 0x540208u) {
                        offSvi3 = 0xBC;
                        s.KnownLayout = true;
                    } else if (ver == 0x540108u || ver == 0x540005u) {
                        offSvi3 = 0xB8;
                        s.KnownLayout = true;
                    } else {
                        s.KnownLayout = false;
                        return s;
                    }

                    Exec(h, "ioctl_update_pm_table", new long[0], 0);
                    // Last float is MISC current at most at 0xBC + 0x30.
                    const int words = 0xF0 / sizeof(long);
                    long[] raw = Exec(h, "ioctl_read_pm_table", new long[0], words);
                    if (raw.Length < words) throw new InvalidDataException("Incomplete PM table.");
                    byte[] bytes = new byte[raw.Length * 8];
                    Buffer.BlockCopy(raw, 0, bytes, 0, bytes.Length);
                    Func<int, float> f = off => BitConverter.ToSingle(bytes, off);

                    s.PptLimit  = f(0x00);
                    s.PptValue  = f(0x04);
                    s.TctlLimit = f(0x28);
                    s.Tctl      = f(0x2C);
                    s.CoreV     = f(offSvi3 + 0x04);
                    s.CoreI     = f(offSvi3 + 0x08);
                    s.CoreW     = s.CoreV * s.CoreI;
                    s.SocV      = f(offSvi3 + 0x18);
                    s.SocI      = f(offSvi3 + 0x1C);
                    s.SocW      = s.SocV * s.SocI;
                    s.MiscV     = f(offSvi3 + 0x2C);
                    s.MiscI     = f(offSvi3 + 0x30);
                    s.MiscW     = s.MiscV * s.MiscI;
                    s.RailSumW  = s.CoreW + s.SocW + s.MiscW;
                    return s;
                }
            } finally { m.ReleaseMutex(); }
        }
    }
}
