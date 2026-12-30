#define NOMINMAX
#include <windows.h>
#include <d3d11.h>
#include <wrl/client.h>
#include <cstdio>
#include <cwchar>
#include <fstream>
#include <cstdlib>
#include "openvr.h"
using Microsoft::WRL::ComPtr;
using namespace vr;
#define CHECK(x) do { HRESULT r=(x); if(FAILED(r)){printf("%s failed %08x\n", #x,unsigned(r)); return 3;} }while(0)
int wmain(int argc,wchar_t **argv) {
    if(argc<2) return 1;
    HMODULE dll=LoadLibraryExW(argv[1],0,LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR|LOAD_LIBRARY_SEARCH_SYSTEM32);
    if(!dll){printf("DLL %lu\n",GetLastError()); return 1;}
    auto init=(decltype(&VR_InitInternal2))GetProcAddress(dll,"VR_InitInternal2");
    auto finish=(decltype(&VR_ShutdownInternal))GetProcAddress(dll,"VR_ShutdownInternal");
    auto get=(decltype(&VR_GetGenericInterface))GetProcAddress(dll,"VR_GetGenericInterface");
    if(!init || !finish || !get) {puts("missing exports");return 1;}
    EVRInitError err{};
    init(&err, VRApplication_Background, nullptr);
    if(err){printf("init error %d\n",int(err));return 2;}
    struct Session { decltype(finish) end; ~Session(){end();} } session{finish};
    auto system=(IVRSystem*)get(IVRSystem_Version,&err);
    auto compositor=(IVRCompositor*)get(IVRCompositor_Version,&err);
    auto overlay=(IVROverlay*)get(IVROverlay_Version,&err);
    printf("system=%d compositor=%d overlay=%d\n", !!system, !!compositor, !!overlay);
    if(overlay)printf("Dashboard=%d\n",overlay->IsDashboardVisible());
    if(!system || !compositor)return 2;
    char driver[128]{};
    system->GetStringTrackedDeviceProperty(0,Prop_TrackingSystemName_String,driver,sizeof(driver));
    auto describe=[&](){
        Compositor_FrameTiming ft{}; ft.m_nSize=sizeof(ft);
        bool ok=compositor->GetFrameTiming(&ft);
        TrackedDevicePose_t hmd{};
        system->GetDeviceToAbsoluteTrackingPose(TrackingUniverseStanding,0,&hmd,1);
        auto m=hmd.mDeviceToAbsoluteTracking.m;
        printf("scene=%u renderer=%u activity=%d tracking=%d valid=%d position=%.4f,%.4f,%.4f frame=%u gpu=%.2f ms dashboard=%d connected=%d driver=%s\n",
            compositor->GetCurrentSceneFocusProcess(),compositor->GetLastFrameRenderer(),(int)system->GetTrackedDeviceActivityLevel(0),(int)hmd.eTrackingResult,hmd.bPoseIsValid,m[0][3],m[1][3],m[2][3],ok?ft.m_nFrameIndex:0,ft.m_flTotalRenderGpuMs,overlay?int(overlay->IsDashboardVisible()):-1,hmd.bDeviceIsConnected,driver);
    };
    describe();
    if(argc>2 && _wtoi(argv[2])>0){for(int j=_wtoi(argv[2]);j>0;j--){Sleep(250);describe();fflush(stdout);}return 0;}
    int idx=-1;system->GetDXGIOutputInfo(&idx);
    ComPtr<IDXGIFactory1> fac; ComPtr<IDXGIAdapter1> adapter;
    CHECK(CreateDXGIFactory1(IID_PPV_ARGS(&fac)));
    CHECK(fac->EnumAdapters1(idx<0?0:idx,&adapter));
    ComPtr<ID3D11Device> dev;ComPtr<ID3D11DeviceContext> ctx;
    CHECK(D3D11CreateDevice(adapter.Get(),D3D_DRIVER_TYPE_UNKNOWN,nullptr,0,nullptr,0,D3D11_SDK_VERSION,&dev,nullptr,&ctx));
    ComPtr<ID3D11Texture2D> tex[2],stage[2];
    D3D11_TEXTURE2D_DESC desc[2]{};
    struct Mirror {
        IVRCompositor* c; void* v[2]{};
        ~Mirror(){for(auto p:v) if(p)c->ReleaseMirrorTextureD3D11(p);}
    } mirror{compositor};
    for(int i=0;i<2;i++){
        float l,r,t,b; system->GetProjectionRaw(EVREye(i),&l,&r,&t,&b);
        auto eye=system->GetEyeToHeadTransform(EVREye(i));
        printf("eye %d offset=%.5f projection=%.5f %.5f %.5f %.5f\n",i,eye.m[0][3],l,r,t,b);
        auto rc=compositor->GetMirrorTextureD3D11(EVREye(i),dev.Get(),&mirror.v[i]);
        if(rc || !mirror.v[i]){printf("mirror error %d\n",int(rc)); return 4;}
        ComPtr<ID3D11Resource> res;
        ((ID3D11ShaderResourceView*)mirror.v[i])->GetResource(&res);
        CHECK(res.As(&tex[i]));
        auto &d=desc[i];tex[i]->GetDesc(&d);
        printf("eye %d dimensions %u %u format %d\n",i,d.Width,d.Height,d.Format);
        d.BindFlags=d.MiscFlags=0; d.CPUAccessFlags=D3D11_CPU_ACCESS_READ; d.Usage=D3D11_USAGE_STAGING;
        CHECK(dev->CreateTexture2D(&d,nullptr,&stage[i]));
    }
    // Read only sparse samples, no mirror images on disk during normal launch.
    if(argc==3 && !std::wcscmp(argv[2],L"--pixels")){
        constexpr int side=96;
        for(int n=0;n<5;n++){
            Sleep(250);
            describe();
            for(int i=0;i<2;i++)ctx->CopyResource(stage[i].Get(),tex[i].Get());
            for(int i=0;i<2;i++){
                auto d=desc[i];
                auto f=unsigned(d.Format);
                if(d.Width<side || d.Height<side ||
                   !(f==27 || f==28 || f==29 || f==87 || f==90 || f==91))return 6;
                D3D11_MAPPED_SUBRESOURCE m{};
                CHECK(ctx->Map(stage[i].Get(),0,D3D11_MAP_READ,0,&m));
                char line[side*side*2+1]{};
                for(int y=0;y<side;y++)for(int x=0;x<side;x++){
                    auto px=static_cast<const unsigned char*>(m.pData)
                        +((2*y+1)*d.Height/(2*side))*m.RowPitch
                        +((2*x+1)*d.Width/(2*side))*4;
                    unsigned l=(px[0]+2u*px[1]+px[2])/4;
                    constexpr char hex[]="0123456789abcdef";
                    line[2*(y*side+x)]=hex[l>>4];
                    line[2*(y*side+x)+1]=hex[l&15];
                }
                ctx->Unmap(stage[i].Get(),0);
                printf("pixels %d %d %s\n",n,i,line);
            }
        }
        describe();
        return 0;
    }
    return 1;
}
