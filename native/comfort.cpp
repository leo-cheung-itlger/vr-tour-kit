// SteamVR client only. Never take scene focus, capture input or write camera state.
#define NOMINMAX
#include <windows.h>
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <ctime>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>
#include "openvr.h"

using namespace vr;
using Ms = ULONGLONG;
using Path = std::filesystem::path;
constexpr int sizePx = 256;
constexpr float widthOverDistance = 5.f;

static float smooth(float x) {
    x = std::clamp(x, 0.f, 1.f);
    return x*x*(3.f-2.f*x);
}

static std::vector<unsigned char> makeRing() {
    std::vector<unsigned char> rgba(sizePx*sizePx*4);
    for (int y=0; y<sizePx; ++y) for (int x=0; x<sizePx; ++x) {
        const float dx = (x+.5f)/sizePx-.5f, dy = (y+.5f)/sizePx-.5f;
        const float slope = std::hypot(dx,dy)*widthOverDistance;
        // Transparent through 28 degrees, feather to black at 44 degrees.
        rgba[(y*sizePx+x)*4+3] = (unsigned char)std::lround(255*smooth((slope-.532f)/(.966f-.532f)));
    }
    return rgba;
}

static std::string readState(const Path &path) {
    HANDLE h = CreateFileW(path.c_str(), GENERIC_READ, FILE_SHARE_READ|FILE_SHARE_WRITE|FILE_SHARE_DELETE,
                           nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (h==INVALID_HANDLE_VALUE) return {};
    char buf[8192];
    DWORD n=0;
    bool ok = ReadFile(h,buf,sizeof(buf),&n,nullptr);
    CloseHandle(h);
    return ok && n<sizeof(buf) ? std::string(buf,n) : std::string{};
}

struct Input {
    long long seq=0, epoch=0, x=0;
    int mask=0;
    bool parse(const std::string &text, long long now) {
        long long stamp, tail, y;
        int focus, enabled;
        std::istringstream f(text);
        return (f >> seq >> stamp >> epoch >> focus >> enabled >> x >> y >> mask >> tail)
            && f.peek()=='\n' && tail==seq && seq>0 && epoch>0 && focus==1 && enabled==1
            && stamp>=now-1 && stamp<=now+1 && mask>=0 && mask<=255;
    }
    bool moving() const {
        // Each axis is two bits. Ignore Shift, Home and opposite keys.
        return ((mask ^ (mask>>1)) & 0x15)!=0;
    }
};

static bool flightReady(const std::string &state, long long now, long long &tick) {
    const auto fields = "\n"+state;
    for (const char *field : {"active=true","runtime=OpenVR","tracking=true","ready=true","paused=false",
            "menu_open=false","panel_open=false","player_input=true","flight_owner=true","fly_enabled=true",
            "walking_camera=false","control_synced=true","relative_mouse=true","mouse_sync_enabled=true"}) {
        if (fields.find(std::string("\n")+field+"\n")==std::string::npos) return false;
    }
    auto number = [&](const char *key) {
        auto i=fields.find(key);
        if (i==std::string::npos) return -1LL;
        char *end=nullptr;
        long long v=std::strtoll(fields.c_str()+i+strlen(key), &end, 10);
        return *end=='\n' ? v : -1LL;
    };
    long long stamp=number("\ntimestamp=");
    tick=number("\ntick_count=");
    return stamp>=now-1 && stamp<=now+1 && tick>0;
}

struct Motion {
    Input previous;
    Ms lastInput=0, lastTick=0, lastMotion=0, lastFrame=0;
    long long tick=0;
    float level=0;
    bool keys=false, mouse=false;
    float update(Ms now, const Input &in, long long cameraTick, bool allowed) {
        keys=mouse=false;
        if (!allowed || previous.epoch!=in.epoch || cameraTick<tick || in.seq<previous.seq ||
            now-lastFrame>200) {
            *this=Motion{};
            if (allowed) {
                previous=in;
                tick=cameraTick;
                lastFrame=lastTick=lastInput=now;
            }
            return 0;
        }
        if (cameraTick!=tick) { tick=cameraTick; lastTick=now; }
        if (in.seq!=previous.seq) {
            mouse=in.x!=previous.x;
            previous=in;
            lastInput=now;
        }
        if (now-lastInput>100 || now-lastTick>220) {
            lastMotion=0;
            level=0;
            lastFrame=now;
            return 0;
        }
        keys=in.moving();
        if (keys || mouse) lastMotion=now;
        float dt=float(std::min<Ms>(now-lastFrame,40));
        lastFrame=now;
        bool darken=lastMotion && now-lastMotion<=140;
        level=std::clamp(level+(darken ? dt/120.f : -dt/360.f),0.f,1.f);
        return smooth(level);
    }
};

static int selfTest() {
    int checks=0;
#define EXPECT(x) do { ++checks; if (!(x)) {printf("FAIL line %d: %s\n",__LINE__,#x);return 1;} } while (0)
    Input in;
    EXPECT(!in.parse("15 100 30 1 1 27 0 1 16\n",100));
    EXPECT(!in.parse("15 100 30 0 1 27 0 1 15\n",100));
    EXPECT(!in.parse("15 100 30 1 1 27 0 1 15\n",103));
    EXPECT(in.parse("15 100 30 1 1 27 0 1 15\n  ",100));
    for (int i: {1,2,4,8,16,32,65,96,5}) { in.mask=i; EXPECT(in.moving()); }
    for (int i: {0,3,12,48,64,128,255}) { in.mask=i; EXPECT(!in.moving()); }
    std::string state="timestamp=100\ntick_count=7\nactive=true\nruntime=OpenVR\ntracking=true\nready=true\n"
        "paused=false\nmenu_open=false\npanel_open=false\nplayer_input=true\nflight_owner=true\nfly_enabled=true\n"
        "walking_camera=false\ncontrol_synced=true\nrelative_mouse=true\nmouse_sync_enabled=true\nerrors=1\n";
    long long tick=0;
    EXPECT(flightReady(state,100,tick) && tick==7);
    EXPECT(!flightReady(state,104,tick));
    for (auto field: {"tracking=true","ready=true","paused=false","menu_open=false","panel_open=false","flight_owner=true"}) {
        auto broken=state;
        broken.erase(broken.find(field),1);
        EXPECT(!flightReady(broken,100,tick));
    }
    Motion m;
    in.mask=0;
    Ms t=1000;
    auto next=[&](){ t+=10; ++in.seq; return m.update(t,in,++tick,true); };
    EXPECT(next()==0 && next()==0);
    in.mask=1;
    EXPECT(next()>0);
    for (int i=0;i<14;++i) next();
    EXPECT(next()==1);
    in.mask=0;
    EXPECT(next()==1);
    for (int i=0;i<24;++i) next();
    EXPECT(m.level>0 && m.level<1);
    for (int i=0;i<30;++i) next();
    EXPECT(next()==0);
    in.x-=4;
    EXPECT(next()>0 && m.mouse);
    EXPECT(m.update(t,in,tick,false)==0);
    in.x=800;
    EXPECT(next()==0 && next()==0);
    ++in.epoch; in.x=0;
    EXPECT(next()==0);
    in.mask=2;
    EXPECT(next()>0);
    t+=110;
    EXPECT(m.update(t,in,tick,true)==0);
    for (int i=0;i<25;++i) { ++in.seq; t+=10; m.update(t,in,tick,true); }
    EXPECT(m.level==0);
    auto pixels=makeRing();
    auto a=[&](int x,int y){return pixels[4*(sizePx*y+x)+3];};
    EXPECT(a(128,128)==0 && a(153,128)==0 && a(168,128)>0 && a(168,128)<255 && a(180,128)==255);
    for (int i=128;i<255;i++) EXPECT(a(i,128)==a(128,255-i) && a(i,128)<=a(i+1,128));
    printf("PASS %d comfort checks\n",checks);
    return 0;
#undef EXPECT
}

struct Ring {
    IVROverlay *api;
    VROverlayHandle_t handle=k_ulOverlayHandleInvalid;
    ~Ring() {
        if (handle!=k_ulOverlayHandleInvalid) {
            api->HideOverlay(handle);
            api->DestroyOverlay(handle);
        }
    }
    bool load() {
        constexpr float distance=4.f;
        HmdMatrix34_t pose={{{1,0,0,0},{0,1,0,0},{0,0,1,-distance}}};
        auto pixels=makeRing();
#define CHECK_VR(call) do { auto e=(api->call); if (e!=VROverlayError_None) {fprintf(stderr,"%s: %d\n",#call,e); return false;} } while (0)
        CHECK_VR(CreateOverlay("local.wukongvr.comfort","Wukong VR Comfort",&handle));
        CHECK_VR(SetOverlayInputMethod(handle,VROverlayInputMethod_None));
        CHECK_VR(SetOverlayAlpha(handle,0));
        CHECK_VR(SetOverlayTransformTrackedDeviceRelative(handle,k_unTrackedDeviceIndex_Hmd,&pose));
        CHECK_VR(SetOverlayWidthInMeters(handle,distance*widthOverDistance));
        CHECK_VR(SetOverlayRaw(handle,pixels.data(),sizePx,sizePx,4));
        for (int i=0;i<100;++i) {
            uint32_t w=0,h=0;
            if (api->GetOverlayTextureSize(handle,&w,&h)==VROverlayError_None && w==sizePx && h==sizePx) return true;
            Sleep(20);
        }
        fprintf(stderr,"Texture did not load\n");
        return false;
    }
    float alpha=0;
    bool set(float a) {
        if (alpha==a) return true;
        CHECK_VR(SetOverlayAlpha(handle,a));
        if (a==0) { CHECK_VR(HideOverlay(handle)); }
        else if (alpha==0) { CHECK_VR(ShowOverlay(handle)); }
        alpha=a;
        return true;
    }
#undef CHECK_VR
};

static bool owns(HWND window,DWORD pid) {
    DWORD owner=0;
    return GetWindowThreadProcessId(window,&owner) && owner==pid;
}

static int run(HANDLE game, HWND window, DWORD pid, const Path &data, const wchar_t *dllPath) {
    const auto guard=data/L"fp_guard_state.txt", camera=data/L"uevr_fp_status.txt";
    const auto status=data/L"comfort_status.txt", disabled=data/L"comfort.disabled";
    HMODULE dll=LoadLibraryExW(dllPath,nullptr,LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR|LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!dll) return 2;
    auto init=(decltype(&VR_InitInternal2))GetProcAddress(dll,"VR_InitInternal2");
    auto finish=(decltype(&VR_ShutdownInternal))GetProcAddress(dll,"VR_ShutdownInternal");
    auto get=(decltype(&VR_GetGenericInterface))GetProcAddress(dll,"VR_GetGenericInterface");
    if (!init || !finish || !get) return 2;
    EVRInitError err{};
    init(&err,VRApplication_Overlay,nullptr);
    if (err) { fprintf(stderr,"OpenVR init %d\n",err); return 3; }
    struct Client { decltype(finish) end; ~Client(){ end(); } } client{finish};
    auto system=(IVRSystem*)get(IVRSystem_Version,&err);
    auto comp=(IVRCompositor*)get(IVRCompositor_Version,&err);
    auto api=(IVROverlay*)get(IVROverlay_Version,&err);
    if (!system || !comp || !api) return 4;
    Ring ring{api};
    if (!ring.load()) return 5;
    Motion motion;
    Ms writeAt=0, cameraAt=0, configAt=0;
    long long tick=0;
    bool cameraOK=false, enabled=true;
    unsigned keyFrames=0, mouseFrames=0, shows=0;
    float peak=0;
    while (WaitForSingleObject(game,0)==WAIT_TIMEOUT && owns(window,pid)) {
        VREvent_t event{};
        while (system->PollNextEvent(&event,sizeof(event))) {
            if (event.eventType==VREvent_Quit) {
                system->AcknowledgeQuit_Exiting();
                return 0;
            }
        }
        const Ms now=GetTickCount64();
        const auto stamp=std::time(nullptr);
        if (now>=configAt) {
            enabled=GetFileAttributesW(disabled.c_str())==INVALID_FILE_ATTRIBUTES;
            configAt=now+250;
        }
        bool foreground=enabled && GetForegroundWindow()==window;
        bool scene=comp->GetCurrentSceneFocusProcess()==pid && comp->GetLastFrameRenderer()==pid &&
                   !api->IsDashboardVisible() && system->IsTrackedDeviceConnected(k_unTrackedDeviceIndex_Hmd);
        if (!foreground || !scene) {
            cameraOK=false;
            cameraAt=0;
        } else if (now>=cameraAt) {
            auto state=readState(camera);
            // Lua truncates the file before each write. Retry an empty read on the next poll.
            if (!state.empty()) {
                cameraOK=flightReady(state,stamp,tick);
                cameraAt=now+25;
            }
        }
        Input in;
        bool allowed=foreground && scene && cameraOK && in.parse(readState(guard),stamp);
        float alpha=motion.update(now,in,tick,allowed);
        bool change=(alpha>0)!=(ring.alpha>0);
        if (!ring.set(alpha)) return 6;
        keyFrames+=motion.keys;
        mouseFrames+=motion.mouse;
        if (change && alpha>0) ++shows;
        if (change || now>=writeAt) {
            float readback=-1;
            if (api->GetOverlayAlpha(ring.handle,&readback)!=VROverlayError_None) return 7;
            bool visible=api->IsOverlayVisible(ring.handle);
            if (visible) peak=std::max(peak,readback);
            std::ofstream out(status);
            out<<"timestamp="<<stamp<<"\npid="<<pid<<"\nclient="<<GetCurrentProcessId()
               <<"\ntexture="<<sizePx<<"\nenabled="<<enabled<<"\nscene="<<scene
               <<"\nforeground="<<foreground<<"\ncamera="<<cameraOK<<"\nvisible="<<visible
               <<"\nalpha="<<readback<<"\npeak_visible_alpha="<<peak<<"\nshows="<<shows
               <<"\nkey_frames="<<keyFrames<<"\nmouse_frames="<<mouseFrames<<"\n";
            writeAt=now+(alpha>0 ? 80 : 1000);
        }
        WaitForSingleObject(game,foreground && scene ? 8 : 80);
    }
    return 0;
}

int wmain(int argc,wchar_t **argv) {
    if (argc==2 && !wcscmp(argv[1],L"--self-test")) return selfTest();
    if (argc!=6) return 1;
    DWORD pid=wcstoul(argv[1],nullptr,10);
    HWND window=(HWND)_wcstoui64(argv[2],nullptr,10);
    HANDLE game=OpenProcess(SYNCHRONIZE|PROCESS_QUERY_LIMITED_INFORMATION,FALSE,pid);
    wchar_t name[32768];
    DWORD n=_countof(name);
    FILETIME birth,end,kernel,user;
    if (!game || !owns(window,pid) || !QueryFullProcessImageNameW(game,0,name,&n) ||
        _wcsicmp(Path(name).filename().c_str(),L"b1-Win64-Shipping.exe") ||
        !GetProcessTimes(game,&birth,&end,&kernel,&user) ||
        (((ULONGLONG)birth.dwHighDateTime<<32)|birth.dwLowDateTime)!=_wcstoui64(argv[3],nullptr,10)) return 8;
    HANDLE mutex=CreateMutexW(nullptr,FALSE,L"Local\\WukongVR.Comfort");
    if (!mutex || GetLastError()==ERROR_ALREADY_EXISTS) return 9;
    int code=run(game,window,pid,argv[4],argv[5]);
    CloseHandle(mutex);
    CloseHandle(game);
    return code;
}
