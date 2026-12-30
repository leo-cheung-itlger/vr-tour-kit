using System;
using System.Windows.Forms;
using System.Runtime.InteropServices;

// Read only held movement keys while the exact game window owns the foreground.
// Arrows are aliases. No hooks, cursor writes, confinement or NOLEGACY.
public sealed class FlightKeys : NativeWindow {
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr w, out int pid);
    [DllImport("user32.dll")] static extern short GetAsyncKeyState(int vk);
    [StructLayout(LayoutKind.Sequential)]
    struct Device { public ushort page,usage; public uint flags; public IntPtr target; }
    [StructLayout(LayoutKind.Sequential)]
    struct Header { public uint type, size; public IntPtr device, wParam; }
    [StructLayout(LayoutKind.Sequential)]
    struct Packet {
        public Header header;
        public ushort flags, pad;
        public uint buttons, rawButtons;
        public int dx, dy;
        public uint extra;
    }
    [DllImport("user32.dll", SetLastError=true)]
    static extern bool RegisterRawInputDevices(ref Device dev, uint count, uint size);
    [DllImport("user32.dll")]
    static extern uint GetRawInputData(IntPtr input, uint cmd, out Packet data, ref uint size, uint header);
    bool registered;
    void Listen(bool enable) {
        if(registered==enable) return;
        // Message-only window. Unregister immediately on focus loss.
        Device d=new Device {page=1,usage=2,flags=enable ? 0x100u : 1u,
                             target=enable ? Handle : IntPtr.Zero};
        if(!RegisterRawInputDevices(ref d,1,(uint)Marshal.SizeOf(typeof(Device))))
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        registered=enable;
    }
    protected override void WndProc(ref Message msg) {
        if(msg.Msg==0xff && registered && Focused()) {
            Packet p;
            uint size=(uint)Marshal.SizeOf(typeof(Packet));
            uint count=GetRawInputData(msg.LParam,0x10000003,out p,ref size,(uint)Marshal.SizeOf(typeof(Header)));
            if(count==size && count==(uint)Marshal.SizeOf(typeof(Packet)) &&
               p.header.type==0 && (p.flags&1)==0 && Focused()) X+=p.dx;
        }
        base.WndProc(ref msg);
    }
    readonly IntPtr window;
    readonly int pid;
    bool neutral;
    public int Focus, Mask;
    public bool Changed;
    public long X;
    public FlightKeys(int process, IntPtr hwnd) {
        pid=process; window=hwnd;
        CreateHandle(new CreateParams { Parent=new IntPtr(-3) });
    }
    bool Focused() {
        int owner;
        return window!=IntPtr.Zero && GetForegroundWindow()==window &&
            GetWindowThreadProcessId(window,out owner)!=0 && owner==pid;
    }
    public static int Direction(int vk) {
        switch(vk) {
            case 87: case 38: return 1;
            case 83: case 40: return 2;
            case 65: case 37: return 4;
            case 68: case 39: return 8;
            case 32: return 16;
            case 17: return 32;
            case 16: return 64;
            case 36: return 128;
            default: return 0;
        }
    }
    static readonly int[] codes={87,38,83,40,65,37,68,39,32,17,16,36};
    public void Sample() {
        int mask=0;
        bool focused=Focused();
        Listen(focused);
        Application.DoEvents();
        if (focused && Focused()) {
            foreach(int vk in codes)
                if(GetAsyncKeyState(vk)<0) mask|=Direction(vk);
        }
        focused=focused && Focused();
        if(!focused) Listen(false);
        Changed=focused!=(Focus==1);
        Focus=focused ? 1 : 0;
        if(!focused || Changed) { neutral=false; X=0; }
        if(focused && mask==0) neutral=true;
        Mask=focused && neutral ? mask : 0;
    }
}
