#include <d3d11.h>
#include <dxgi1_2.h>

// SDK interface IDs without an import dependency on dxguid.lib.
static const IID sd_iid_dxgi_factory1 = {0x770aae78,0xf26f,0x4dba,{0xa8,0x29,0x25,0x3c,0x83,0xd1,0xb3,0x87}};
static const IID sd_iid_dxgi_output1 = {0x00cddea8,0x939b,0x4b83,{0xa3,0x40,0xa6,0x85,0x22,0x66,0x66,0xcc}};
static const IID sd_iid_d3d11_texture2d = {0x6f15aaf2,0xd208,0x4e89,{0x9a,0xb4,0x48,0x95,0x35,0xd3,0x4f,0x9c}};

typedef HRESULT (WINAPI *CreateFactoryFn)(REFIID,void **);
typedef HRESULT (WINAPI *CreateDeviceFn)(IDXGIAdapter *,D3D_DRIVER_TYPE,HMODULE,UINT,
  const D3D_FEATURE_LEVEL *,UINT,UINT,ID3D11Device **,D3D_FEATURE_LEVEL *,ID3D11DeviceContext **);
static struct {
  HMONITOR monitor;
  LUID adapter_luid;
  BOOL protected_context;
  IDXGIOutputDuplication *dup;
  ID3D11Device *device;
  ID3D11DeviceContext *context;
  ID3D11Texture2D *staging;
  UINT width,height;
} dx;
static volatile LONG dx_reset;
static BOOL separate_pointer;
static int64_t dx_retry;

#include "skydive_mf.h"

static void release_dx_dup(void) {
  if (dx.staging) ID3D11Texture2D_Release(dx.staging);
  if (dx.dup) IDXGIOutputDuplication_Release(dx.dup);
  dx.staging=NULL;
  dx.dup=NULL;
  dx.width=dx.height=0;
  separate_pointer=FALSE;
}
static void release_dx(void) {
  release_dx_dup();
  if (dx.context) ID3D11DeviceContext_Release(dx.context);
  if (dx.device) ID3D11Device_Release(dx.device);
  memset(&dx,0,sizeof dx);
}

static BOOL open_dx(HMONITOR monitor) {
  static HMODULE dxgi;
  if (!dxgi) dxgi=LoadLibraryW(L"dxgi.dll");
  if (!dxgi) return FALSE;
  CreateFactoryFn factory_fn;
  FARPROC f=GetProcAddress(dxgi,"CreateDXGIFactory1");
  memcpy(&factory_fn,&f,sizeof f);
  IDXGIFactory1 *factory=NULL;
  if (!factory_fn || FAILED(factory_fn(&sd_iid_dxgi_factory1,(void **)&factory))) return FALSE;
  for (UINT i=0; !dx.dup; ++i) {
    IDXGIAdapter1 *adapter=NULL;
    if (FAILED(IDXGIFactory1_EnumAdapters1(factory,i,&adapter))) break;
    for (UINT j=0; !dx.dup; ++j) {
      IDXGIOutput *output=NULL;
      if (FAILED(IDXGIAdapter1_EnumOutputs(adapter,j,&output))) break;
      DXGI_OUTPUT_DESC desc;
      DXGI_ADAPTER_DESC1 ad;
      IDXGIOutput1 *one=NULL;
      if (SUCCEEDED(IDXGIOutput_GetDesc(output,&desc)) && desc.Monitor==monitor &&
          desc.Rotation==DXGI_MODE_ROTATION_IDENTITY &&
          SUCCEEDED(IDXGIAdapter1_GetDesc1(adapter,&ad)) &&
          SUCCEEDED(IDXGIOutput_QueryInterface(output,&sd_iid_dxgi_output1,(void **)&one))) {
        if (dx.device && (memcmp(&ad.AdapterLuid,&dx.adapter_luid,sizeof ad.AdapterLuid) ||
            FAILED(ID3D11Device_GetDeviceRemovedReason(dx.device)) ||
            FAILED(IDXGIOutput1_DuplicateOutput(one,(IUnknown *)dx.device,&dx.dup))))
          release_dx();
        if (!dx.dup && video_device((IDXGIAdapter *)adapter,&dx.device,&dx.context)) {
          dx.adapter_luid=ad.AdapterLuid;
          dx.protected_context=protect_video_device(dx.device);
          if (FAILED(IDXGIOutput1_DuplicateOutput(one,(IUnknown *)dx.device,&dx.dup)))
            release_dx();
        }
        if (dx.dup) dx.monitor=monitor;
        IDXGIOutput1_Release(one);
      }
      IDXGIOutput_Release(output);
    }
    IDXGIAdapter1_Release(adapter);
  }
  IDXGIFactory1_Release(factory);
  return dx.dup!=NULL;
}

static BOOL dx_excluded(const int32_t *bounds) {
  return InterlockedCompareExchange(&overlay_active,0,0) != 0 || parent_qcc_on_monitor(bounds);
}

// Yield to Magnification for window filtering. GDI is the unfiltered fallback.
// Check again before publishing a frame in case a panel opened during capture.
// Use GDI also on a static screen when duplication has no post-fence frame.
static BOOL copy_dx(HMONITOR m,HDC dc,int w,int h,const int32_t *bounds,int64_t *mono,int64_t *wall,
                    int64_t fence,BOOL *draw_pointer,sd_grid *grid,BYTE *dib,int excluded_count) {
  if (InterlockedExchange(&dx_reset,0)) {
    close_mag();
    release_dx();
    dx_retry=0;
  }
  if (excluded_count || InterlockedCompareExchange(&overlay_active,0,0)) {
    release_dx_dup();
    if (dx.device && FAILED(ID3D11Device_GetDeviceRemovedReason(dx.device))) release_dx();
    return FALSE;
  }
  if (sd_mono_us()<dx_retry) return FALSE;
  if (dx.monitor!=m) release_dx_dup();
  if (!dx.dup && !open_dx(m)) {
    dx_retry=sd_mono_us()+5000000;
    return FALSE;
  }
  DXGI_OUTDUPL_FRAME_INFO info;
  IDXGIResource *resource=NULL;
  HRESULT hr=IDXGIOutputDuplication_AcquireNextFrame(dx.dup,0,&info,&resource);
  if (hr==DXGI_ERROR_WAIT_TIMEOUT) return FALSE;
  if (FAILED(hr)) {
    if (grid && mf.dev && (hr==DXGI_ERROR_DEVICE_REMOVED || hr==DXGI_ERROR_DEVICE_RESET ||
                           hr==DXGI_ERROR_ACCESS_LOST)) fail_mf();
    release_dx();
    dx_retry=sd_mono_us()+1000000;
    return FALSE;
  }
  BOOL ok=FALSE, reset=FALSE;
  ID3D11Texture2D *src=NULL;
  D3D11_TEXTURE2D_DESC desc;
  LARGE_INTEGER now,freq;
  if (info.LastMouseUpdateTime.QuadPart) separate_pointer=info.PointerPosition.Visible;
  int64_t received=sd_mono_us();
  if (!QueryPerformanceCounter(&now) || !QueryPerformanceFrequency(&freq)) goto done;
  int64_t age=sd_present_age_us(now.QuadPart,info.LastPresentTime.QuadPart,freq.QuadPart);
  if (age<0 || received-age<fence) goto done;
  int64_t wall_ms=sd_now_ms();
  if (FAILED(IDXGIResource_QueryInterface(resource,&sd_iid_d3d11_texture2d,(void **)&src))) {
    reset=TRUE;
    goto done;
  }
  ID3D11Texture2D_GetDesc(src,&desc);
  if (desc.Width!=(UINT)bounds[2] || desc.Height!=(UINT)bounds[3] ||
      desc.Format!=DXGI_FORMAT_B8G8R8A8_UNORM) { reset=TRUE; goto done; }
  if (encode_dx(src,desc.Width,desc.Height,w,h,grid,received-age,separate_pointer,dib)) {
    if (dx_excluded(bounds)) {
      finish_frame();
      goto done;
    }
    *mono=received-age;
    *wall=wall_ms-age/1000;
    *draw_pointer=separate_pointer;
    ok=TRUE;
    goto done;
  }
  if (!dx.staging || dx.width!=desc.Width || dx.height!=desc.Height) {
    if (dx.staging) ID3D11Texture2D_Release(dx.staging);
    dx.staging=NULL;
    desc.Usage=D3D11_USAGE_STAGING;
    desc.BindFlags=desc.MiscFlags=0;
    desc.CPUAccessFlags=D3D11_CPU_ACCESS_READ;
    if (FAILED(ID3D11Device_CreateTexture2D(dx.device,&desc,NULL,&dx.staging))) {
      reset=TRUE;
      goto done;
    }
    dx.width=desc.Width; dx.height=desc.Height;
  }
  ID3D11DeviceContext_CopyResource(dx.context,(ID3D11Resource *)dx.staging,(ID3D11Resource *)src);
  D3D11_MAPPED_SUBRESOURCE map;
  if (FAILED(ID3D11DeviceContext_Map(dx.context,(ID3D11Resource *)dx.staging,0,D3D11_MAP_READ,0,&map))) {
    reset=TRUE;
    goto done;
  }
  if ((map.RowPitch & 3) || map.RowPitch / 4 < dx.width) {
    ID3D11DeviceContext_Unmap(dx.context,(ID3D11Resource *)dx.staging,0);
    reset=TRUE;
    goto done;
  }
  BITMAPINFO bi={0};
  bi.bmiHeader.biSize=sizeof(BITMAPINFOHEADER);
  bi.bmiHeader.biWidth=(LONG)(map.RowPitch/4);
  bi.bmiHeader.biHeight=-(LONG)dx.height;
  bi.bmiHeader.biPlanes=1;
  bi.bmiHeader.biBitCount=32;
  int rows=StretchDIBits(dc,0,0,w,h,0,0,dx.width,dx.height,map.pData,&bi,DIB_RGB_COLORS,SRCCOPY);
  GdiFlush();
  ID3D11DeviceContext_Unmap(dx.context,(ID3D11Resource *)dx.staging,0);
  if (rows>0 && !dx_excluded(bounds)) {
    *mono=received-age;
    *wall=wall_ms-age/1000;
    *draw_pointer=separate_pointer;
    ok=TRUE;
  }
done:
  if (src) ID3D11Texture2D_Release(src);
  IDXGIResource_Release(resource);
  if (FAILED(IDXGIOutputDuplication_ReleaseFrame(dx.dup)) || reset) {
    if (grid && mf.dev) {
      if (gpu_frame) ok=FALSE;
      fail_mf();
    }
    release_dx();
  }
  return ok;
}
