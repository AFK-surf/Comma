// Included after the DXGI device declarations. Keep the MF ABI private:
// SDK headers differ between Windows clang and Zig's MinGW sysroot.
#pragma once

static const GUID sd_IID_ID3D11VideoDevice = {
    0x10ec4d5b, 0x975a, 0x4689, {0xb9, 0xe4, 0xd0, 0xaa, 0xc3, 0x0f, 0xe3, 0x33}};
static const GUID sd_IID_ID3D11VideoContext = {
    0x61f21c45, 0x3c0e, 0x4a74, {0x9c, 0xea, 0x67, 0x10, 0x0d, 0x9a, 0xd5, 0xe4}};
static const GUID sd_IID_IMFTransform = {
    0xbf94c121, 0x5b05, 0x4e6f, {0x80, 0x00, 0xba, 0x59, 0x89, 0x61, 0x41, 0x4d}};
static const GUID sd_IID_IMFMediaEventGenerator = {
    0x2cd0bd52, 0xbcd5, 0x4b89, {0xb6, 0x2c, 0xea, 0xdc, 0x0c, 0x03, 0x1e, 0x7d}};
static const GUID sd_MFT_CATEGORY_VIDEO_ENCODER = {
    0xf79eac7d, 0xe545, 0x4387, {0xbd, 0xee, 0xd6, 0x47, 0xd7, 0xbd, 0xe4, 0x2a}};
static const GUID sd_MF_TRANSFORM_ASYNC = {
    0xf81a699a, 0x649a, 0x497d, {0x8c, 0x73, 0x29, 0xf8, 0xfe, 0xd6, 0xad, 0x7a}};
static const GUID sd_MF_TRANSFORM_ASYNC_UNLOCK = {
    0xe5666d6b, 0x3422, 0x4eb6, {0xa4, 0x21, 0xda, 0x7d, 0xb1, 0xf8, 0xe2, 0x07}};
static const GUID sd_MF_MT_MAJOR_TYPE = {
    0x48eba18e, 0xf8c9, 0x4687, {0xbf, 0x11, 0x0a, 0x74, 0xc9, 0xf9, 0x6a, 0x8f}};
static const GUID sd_MF_MT_SUBTYPE = {
    0xf7e34c9a, 0x42e8, 0x4714, {0xb7, 0x4b, 0xcb, 0x29, 0xd7, 0x2c, 0x35, 0xe5}};
static const GUID sd_MF_MT_FRAME_SIZE = {
    0x1652c33d, 0xd6b2, 0x4012, {0xb8, 0x34, 0x72, 0x03, 0x08, 0x49, 0xa3, 0x7d}};
static const GUID sd_MF_MT_FRAME_RATE = {
    0xc459a2e8, 0x3d2c, 0x4e44, {0xb1, 0x32, 0xfe, 0xe5, 0x15, 0x6c, 0x7b, 0xb0}};
static const GUID sd_MF_MT_INTERLACE_MODE = {
    0xe2724bb8, 0xe676, 0x4806, {0xb4, 0xb2, 0xa8, 0xd6, 0xef, 0xb4, 0x4c, 0xcd}};
static const GUID sd_MF_MT_AVG_BITRATE = {
    0x20332624, 0xfb0d, 0x4d9e, {0xbd, 0x0d, 0xcb, 0xf6, 0x78, 0x6c, 0x10, 0x2e}};
static const GUID sd_MF_MT_MPEG2_PROFILE = {
    0xad76a80b, 0x2d5c, 0x4e0b, {0xb3, 0x75, 0x64, 0xe5, 0x20, 0x13, 0x70, 0x36}};
static const GUID sd_MF_MT_VIDEO_PRIMARIES = {
    0xdbfbe4d7, 0x0740, 0x4ee0, {0x81, 0x92, 0x85, 0x0a, 0xb0, 0xe2, 0x19, 0x35}};
static const GUID sd_MF_MT_TRANSFER_FUNCTION = {
    0x5fb0fce9, 0xbe5c, 0x4935, {0xa8, 0x11, 0xec, 0x83, 0x8f, 0x8e, 0xed, 0x93}};
static const GUID sd_MF_MT_VIDEO_NOMINAL_RANGE = {
    0xc21b8ee5,0xb956,0x4071,{0x8d,0xaf,0x32,0x5e,0xdf,0x5c,0xab,0x11}};
static const GUID sd_MF_MT_YUV_MATRIX = {
    0x3e23d450, 0x2c75, 0x4d25, {0xa0, 0x0e, 0xb9, 0x16, 0x70, 0xd1, 0x23, 0x27}};
static const GUID sd_MF_MT_MPEG_SEQUENCE_HEADER = {
    0x3c036de7, 0x3ad0, 0x4c9e, {0x92, 0x16, 0xee, 0x6d, 0x6a, 0xc2, 0x1c, 0xb3}};
static const GUID sd_MFMediaType_Video = {
    0x73646976, 0x0000, 0x0010, {0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71}};
static const GUID sd_AVLowLatencyMode = {
    0x9c27891a, 0xed7a, 0x40e1, {0x88, 0xe8, 0xb2, 0x27, 0x27, 0xa0, 0x24, 0xee}};
static const GUID sd_AVEncMPVDefaultBPictureCount = {
    0x8d390aac, 0xdc5c, 0x4200, {0xb5, 0x7f, 0x81, 0x4d, 0x04, 0xba, 0xba, 0xb2}};
static const GUID sd_AVEncCommonRateControlMode = {
    0x1c0608e9, 0x370c, 0x4710, {0x8a, 0x58, 0xcb, 0x61, 0x81, 0xc4, 0x24, 0x23}};
static const GUID sd_AVEncCommonMeanBitRate = {
    0xf7222374, 0x2144, 0x4815, {0xb5, 0x50, 0xa3, 0x7f, 0x8e, 0x12, 0xee, 0x52}};
static const GUID sd_AVEncVideoForceKeyFrame = {
    0x398c1b98, 0x8353, 0x475a, {0x9e, 0xf2, 0x8f, 0x26, 0x5d, 0x26, 0x3, 0x45}};
static const GUID sd_AVEncMPVGOPSize = {
    0x95f31b26, 0x95a4, 0x41aa, {0x93, 0x03, 0x24, 0x6a, 0x7f, 0xc6, 0xee, 0xf1}};
static const GUID sd_codec = {0x901db4c7, 0x31ce, 0x41a2, {0x85, 0xdc, 0x8f, 0xa0, 0xbf, 0x41, 0xb8, 0xda}};
static const GUID sd_multi = {0x9b7e4e00, 0x342c, 0x4106, {0xa1, 0x9f, 0x4f, 0x27, 0x04, 0xf6, 0x89, 0xf0}};
static const GUID sd_nv12 = {0x3231564e, 0, 0x10, {0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71}};
static const GUID sd_h264 = {0x34363248, 0, 0x10, {0x80, 0, 0, 0xaa, 0, 0x38, 0x9b, 0x71}};

// Unused method slots are function pointers too. IMFActivate, IMFMediaEvent,
// IMFSample and IMFMediaType share the first 33 IMFAttributes slots.
typedef struct {
  DWORD flags, size, alignment;
} SdInfo;
typedef struct {
  LONGLONG latency;
  DWORD flags, size, lookahead, alignment;
} SdInputInfo;
typedef struct SdSample SdSample;
typedef struct {
  DWORD stream;
  SdSample *sample;
  DWORD status;
  IUnknown *events;
} SdOutput;
typedef struct {
  GUID major, sub;
} SdType;
#define SD_METHOD(name, ...) HRESULT(STDMETHODCALLTYPE *name)(void *, __VA_ARGS__)
typedef struct {
  FARPROC before[7];
  SD_METHOD(GetUINT32, REFGUID, UINT32 *);
  FARPROC get64[2];
  SD_METHOD(GetGUID, REFGUID, GUID *);
  FARPROC strings[4];
  SD_METHOD(GetBlob, REFGUID, BYTE *, UINT32, UINT32 *);
  FARPROC other[5];
  SD_METHOD(SetUINT32, REFGUID, UINT32);
  SD_METHOD(SetUINT64, REFGUID, UINT64);
  FARPROC real;
  SD_METHOD(SetGUID, REFGUID, REFGUID);
  FARPROC rest[8];
} SdAttrVT;
typedef struct {
  SdAttrVT *lpVtbl;
} SdAttr;
typedef struct {
  SdAttrVT attrs;
  SD_METHOD(ActivateObject, REFIID, void **);
  HRESULT(STDMETHODCALLTYPE *ShutdownObject)(void *);
} SdActivateVT;
typedef struct {
  SdActivateVT *lpVtbl;
} SdActivate;
typedef struct {
  SdAttrVT attrs;
  SD_METHOD(GetType, DWORD *);
  FARPROC extended;
  SD_METHOD(GetStatus, HRESULT *);
} SdEventVT;
typedef struct {
  SdEventVT *lpVtbl;
} SdEvent;
typedef struct {
  FARPROC base[3];
  SD_METHOD(GetEvent, DWORD, SdEvent **);
} SdEventsVT;
typedef struct {
  SdEventsVT *lpVtbl;
} SdEvents;
typedef struct {
  FARPROC base[3];
  SD_METHOD(Lock, BYTE **, DWORD *, DWORD *);
  HRESULT(STDMETHODCALLTYPE *Unlock)(void *);
  FARPROC length;
  SD_METHOD(SetCurrentLength, DWORD);
} SdBufferVT;
typedef struct {
  SdBufferVT *lpVtbl;
} SdBuffer;
typedef struct {
  SdAttrVT attrs;
  FARPROC flagsAndTime[3];
  SD_METHOD(SetSampleTime, LONGLONG);
  FARPROC duration;
  SD_METHOD(SetSampleDuration, LONGLONG);
  FARPROC buffers[2];
  SD_METHOD(ConvertToContiguousBuffer, SdBuffer **);
  SD_METHOD(AddBuffer, SdBuffer *);
} SdSampleVT;
struct SdSample {
  SdSampleVT *lpVtbl;
};
typedef struct {
  FARPROC base[6];
  SD_METHOD(GetInputStreamInfo, DWORD, SdInputInfo *);
  SD_METHOD(GetOutputStreamInfo, DWORD, SdInfo *);
  SD_METHOD(GetAttributes, SdAttr **);
  FARPROC streams[5];
  SD_METHOD(GetOutputAvailableType, DWORD, DWORD, SdAttr **);
  SD_METHOD(SetInputType, DWORD, SdAttr *, DWORD);
  SD_METHOD(SetOutputType, DWORD, SdAttr *, DWORD);
  FARPROC input;
  SD_METHOD(GetOutputCurrentType, DWORD, SdAttr **);
  FARPROC status[4];
  SD_METHOD(ProcessMessage, DWORD, ULONG_PTR);
  SD_METHOD(ProcessInput, DWORD, SdSample *, DWORD);
  SD_METHOD(ProcessOutput, DWORD, DWORD, SdOutput *, DWORD *);
} SdTransformVT;
typedef struct {
  SdTransformVT *lpVtbl;
} SdTransform;
typedef struct {
  FARPROC base[7];
  SD_METHOD(ResetDevice, IUnknown *, UINT);
} SdManagerVT;
typedef struct {
  SdManagerVT *lpVtbl;
} SdManager;
typedef struct {
  FARPROC base[9];
  SD_METHOD(SetValue, REFGUID, VARIANT *);
} SdCodecVT;
typedef struct {
  SdCodecVT *lpVtbl;
} SdCodec;
typedef struct {
  FARPROC base[5];
  BOOL(STDMETHODCALLTYPE *SetMultithreadProtected)(void *, BOOL);
} SdMultiVT;
typedef struct {
  SdMultiVT *lpVtbl;
} SdMulti;
#undef SD_METHOD
#define SD_DROP(obj)                                                                                         \
  do {                                                                                                       \
    if (obj) {                                                                                               \
      IUnknown_Release((IUnknown *)(obj));                                                                   \
      (obj) = NULL;                                                                                          \
    }                                                                                                        \
  } while (0)

static struct {
  HRESULT(WINAPI *MFStartup)(ULONG, DWORD);
  HRESULT(WINAPI *MFShutdown)(void);
  HRESULT(WINAPI *MFTEnumEx)(GUID, UINT32, const SdType *, const SdType *, SdActivate ***, UINT32 *);
  HRESULT(WINAPI *MFCreateMediaType)(SdAttr **);
  HRESULT(WINAPI *MFCreateSample)(SdSample **);
  HRESULT(WINAPI *MFCreateMemoryBuffer)(DWORD, SdBuffer **);
  HRESULT(WINAPI *MFCreateDXGISurfaceBuffer)(REFIID, IUnknown *, UINT, BOOL, SdBuffer **);
  HRESULT(WINAPI *MFCreateDXGIDeviceManager)(UINT *, SdManager **);
} api;

static BOOL start_mf(void) {
  static HMODULE lib;
  if (!lib)
    lib = LoadLibraryW(L"mfplat.dll");
  if (!lib)
    return FALSE;
#define SD_LOAD(fn)                                                                                          \
  do {                                                                                                       \
    FARPROC proc = GetProcAddress(lib, #fn);                                                                 \
    if (!proc)                                                                                               \
      return FALSE;                                                                                          \
    memcpy(&api.fn, &proc, sizeof proc);                                                                     \
  } while (0)
  SD_LOAD(MFStartup);
  SD_LOAD(MFShutdown);
  SD_LOAD(MFTEnumEx);
  SD_LOAD(MFCreateMediaType);
  SD_LOAD(MFCreateSample);
  SD_LOAD(MFCreateMemoryBuffer);
  SD_LOAD(MFCreateDXGISurfaceBuffer);
  SD_LOAD(MFCreateDXGIDeviceManager);
#undef SD_LOAD
  return SUCCEEDED(api.MFStartup(0x20070, 0));
}

static BOOL protect_video_device(ID3D11Device *dev) {
  SdMulti *multi = NULL;
  if (FAILED(ID3D11Device_QueryInterface(dev, &sd_multi, (void **)&multi)))
    return FALSE;
  multi->lpVtbl->SetMultithreadProtected(multi, TRUE);
  SD_DROP(multi);
  return TRUE;
}

static BOOL video_device(IDXGIAdapter *adapter, ID3D11Device **dev, ID3D11DeviceContext **ctx) {
  static HMODULE lib;
  if (!lib)
    lib = LoadLibraryW(L"d3d11.dll");
  if (!lib)
    return FALSE;
  FARPROC proc = GetProcAddress(lib, "D3D11CreateDevice");
  CreateDeviceFn create;
  if (!proc)
    return FALSE;
  memcpy(&create, &proc, sizeof proc);
  D3D_DRIVER_TYPE type = adapter ? D3D_DRIVER_TYPE_UNKNOWN : D3D_DRIVER_TYPE_HARDWARE;
  UINT bgra = D3D11_CREATE_DEVICE_BGRA_SUPPORT;
  return SUCCEEDED(create(adapter, type, NULL, bgra | D3D11_CREATE_DEVICE_VIDEO_SUPPORT, NULL, 0,
                          D3D11_SDK_VERSION, dev, NULL, ctx)) ||
         SUCCEEDED(create(adapter, type, NULL, bgra, NULL, 0, D3D11_SDK_VERSION, dev, NULL, ctx));
}

typedef struct {
  ID3D11VideoProcessorEnumerator *enumerator;
  ID3D11VideoProcessor *processor;
  ID3D11VideoProcessorOutputView *view;
  ID3D11Texture2D *texture;
} SdBlit;
static struct {
  ID3D11Device *dev;
  ID3D11DeviceContext *ctx;
  ID3D11VideoDevice *video;
  ID3D11VideoContext *vc;
  SdBlit scale, grid, convert;
  ID3D11Texture2D *readback, *grid_stage;
  UINT w, h, sw, sh;
  BOOL started;
  SdManager *manager;
  SdActivate *activation;
  SdTransform *encoder;
  SdEvents *events;
  SdCodec *codec;
  UINT32 credits, rate, header_len;
  BYTE header[4096];
  int64_t last_idr, last_frame;
  int idr_miss;
  BYTE *au;
  DWORD length;
} mf;

static int32_t request_idr = 1;
static int64_t retry_hw;
static int hw_failures;
static uint32_t target_rate = UINT32_MAX;
static BOOL gpu_frame, mf_reset;

static void finish_frame(void) {
  if (mf.au)
    request_idr = 1;
  free(mf.au);
  mf.au = NULL;
  mf.length = 0;
  gpu_frame = FALSE;
}
static void drop_blit(SdBlit *b) {
  SD_DROP(b->view);
  SD_DROP(b->texture);
  SD_DROP(b->processor);
  SD_DROP(b->enumerator);
}
static void drop_transform(void) {
  if (mf.encoder)
    mf.encoder->lpVtbl->ProcessMessage(mf.encoder, 0, 0); // FLUSH
  SD_DROP(mf.events);
  SD_DROP(mf.codec);
  SD_DROP(mf.encoder);
  if (mf.activation)
    mf.activation->lpVtbl->ShutdownObject(mf.activation);
  SD_DROP(mf.activation);
}
static void close_hw_enc(void) {
  finish_frame();
  drop_transform();
  SD_DROP(mf.manager);
  if (mf.started)
    api.MFShutdown();
  drop_blit(&mf.scale);
  drop_blit(&mf.grid);
  drop_blit(&mf.convert);
  SD_DROP(mf.readback);
  SD_DROP(mf.grid_stage);
  SD_DROP(mf.vc);
  SD_DROP(mf.video);
  SD_DROP(mf.ctx);
  SD_DROP(mf.dev);
  memset(&mf, 0, sizeof mf);
  mf_reset = FALSE;
  request_idr = 1;
}
static void fail_mf(void) {
  close_hw_enc();
  sd_hw_failure(&request_idr, &retry_hw, &hw_failures, sd_mono_us(), 0);
}

static BOOL make_blit(SdBlit *b, UINT sw, UINT sh, UINT w, UINT h, DXGI_FORMAT fmt, ID3D11Texture2D **stage) {
  D3D11_VIDEO_PROCESSOR_CONTENT_DESC d = {0};
  d.InputWidth = sw;
  d.InputHeight = sh;
  d.OutputWidth = w;
  d.OutputHeight = h;
  d.InputFrameRate.Numerator = d.OutputFrameRate.Numerator = 10;
  d.InputFrameRate.Denominator = d.OutputFrameRate.Denominator = 1;
  D3D11_TEXTURE2D_DESC t = {0};
  t.Width = w;
  t.Height = h;
  t.Format = fmt;
  t.MipLevels = t.ArraySize = t.SampleDesc.Count = 1;
  t.BindFlags = D3D11_BIND_RENDER_TARGET;
  D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC v = {0};
  v.ViewDimension = D3D11_VPOV_DIMENSION_TEXTURE2D;
  if (FAILED(mf.video->lpVtbl->CreateVideoProcessorEnumerator(mf.video, &d, &b->enumerator)) ||
      FAILED(mf.video->lpVtbl->CreateVideoProcessor(mf.video, b->enumerator, 0, &b->processor)) ||
      FAILED(ID3D11Device_CreateTexture2D(mf.dev, &t, NULL, &b->texture)) ||
      FAILED(mf.video->lpVtbl->CreateVideoProcessorOutputView(mf.video, (ID3D11Resource *)b->texture,
                                                              b->enumerator, &v, &b->view)))
    return FALSE;
  D3D11_VIDEO_PROCESSOR_COLOR_SPACE in_cs = {0}, out_cs = {0};
  in_cs.YCbCr_Matrix = 1;
  if (fmt == DXGI_FORMAT_NV12) {
    out_cs.YCbCr_Matrix = 1;
    out_cs.Nominal_Range = 1; // Studio YUV
  } else {
    out_cs.Nominal_Range = 2; // Full RGB
  }
  mf.vc->lpVtbl->VideoProcessorSetStreamColorSpace(mf.vc, b->processor, 0, &in_cs);
  mf.vc->lpVtbl->VideoProcessorSetOutputColorSpace(mf.vc, b->processor, &out_cs);
  if (!stage)
    return TRUE;
  t.Usage = D3D11_USAGE_STAGING;
  t.BindFlags = 0;
  t.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
  return SUCCEEDED(ID3D11Device_CreateTexture2D(mf.dev, &t, NULL, stage));
}
static BOOL blit(SdBlit *b, ID3D11Texture2D *src) {
  D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC v = {0};
  v.ViewDimension = D3D11_VPIV_DIMENSION_TEXTURE2D;
  D3D11_VIDEO_PROCESSOR_STREAM stream = {0};
  stream.Enable = TRUE;
  if (FAILED(mf.video->lpVtbl->CreateVideoProcessorInputView(mf.video, (ID3D11Resource *)src, b->enumerator,
                                                             &v, &stream.pInputSurface)))
    return FALSE;
  HRESULT hr = mf.vc->lpVtbl->VideoProcessorBlt(mf.vc, b->processor, b->view, 0, 1, &stream);
  SD_DROP(stream.pInputSurface);
  return SUCCEEDED(hr);
}

static BOOL set_media(BOOL output) {
  SdAttr *a = NULL;
  if (FAILED(api.MFCreateMediaType(&a)))
    return FALSE;
  SdAttrVT *v = a->lpVtbl;
  BOOL ok = SUCCEEDED(v->SetGUID(a, &sd_MF_MT_MAJOR_TYPE, &sd_MFMediaType_Video)) &&
            SUCCEEDED(v->SetGUID(a, &sd_MF_MT_SUBTYPE, output ? &sd_h264 : &sd_nv12)) &&
            SUCCEEDED(v->SetUINT64(a, &sd_MF_MT_FRAME_SIZE, ((UINT64)mf.w << 32) | mf.h)) &&
            SUCCEEDED(v->SetUINT64(a, &sd_MF_MT_FRAME_RATE, ((UINT64)10 << 32) | 1)) &&
            SUCCEEDED(v->SetUINT32(a, &sd_MF_MT_INTERLACE_MODE, 2)) &&
            SUCCEEDED(v->SetUINT32(a, &sd_MF_MT_VIDEO_PRIMARIES, 2)) &&
            SUCCEEDED(v->SetUINT32(a, &sd_MF_MT_TRANSFER_FUNCTION, 5)) &&
            SUCCEEDED(v->SetUINT32(a, &sd_MF_MT_YUV_MATRIX, 1)) &&
            SUCCEEDED(v->SetUINT32(a, &sd_MF_MT_VIDEO_NOMINAL_RANGE, 2));
  SdTransform *t = mf.encoder;
  if (output)
    ok = ok && SUCCEEDED(v->SetUINT32(a, &sd_MF_MT_AVG_BITRATE, mf.rate)) &&
         SUCCEEDED(v->SetUINT32(a, &sd_MF_MT_MPEG2_PROFILE, 66)) &&
         SUCCEEDED(t->lpVtbl->SetOutputType(t, 0, a, 0));
  else
    ok = ok && SUCCEEDED(t->lpVtbl->SetInputType(t, 0, a, 0));
  SD_DROP(a);
  return ok;
}

static void cache_header(void) {
  SdAttr *a = NULL;
  if (SUCCEEDED(mf.encoder->lpVtbl->GetOutputCurrentType(mf.encoder, 0, &a))) {
    UINT32 n = 0;
    mf.header_len =
        SUCCEEDED(a->lpVtbl->GetBlob(a, &sd_MF_MT_MPEG_SEQUENCE_HEADER, mf.header, sizeof mf.header, &n)) ? n
                                                                                                          : 0;
    SD_DROP(a);
  }
}
static BOOL codec_value(REFGUID key, UINT32 value) {
  if (!mf.codec)
    return FALSE;
  VARIANT v = {0};
  if (key == &sd_AVLowLatencyMode) {
    V_VT(&v) = VT_BOOL;
    V_BOOL(&v) = VARIANT_TRUE;
  } else {
    V_VT(&v) = VT_UI4;
    V_UI4(&v) = value;
  }
  return SUCCEEDED(mf.codec->lpVtbl->SetValue(mf.codec, key, &v));
}

static BOOL activate_mf(SdActivate *activate) {
  if (FAILED(activate->lpVtbl->ActivateObject(activate, &sd_IID_IMFTransform, (void **)&mf.encoder)))
    return FALSE;
  mf.activation = activate;
  IUnknown_AddRef((IUnknown *)activate);
  SdTransform *t = mf.encoder;
  SdAttr *a = NULL;
  if (SUCCEEDED(t->lpVtbl->GetAttributes(t, &a))) {
    UINT32 async = 0;
    a->lpVtbl->GetUINT32(a, &sd_MF_TRANSFORM_ASYNC, &async);
    BOOL unlocked = !async || (SUCCEEDED(a->lpVtbl->SetUINT32(a, &sd_MF_TRANSFORM_ASYNC_UNLOCK, TRUE)) &&
                               SUCCEEDED(IUnknown_QueryInterface(
                                   (IUnknown *)t, &sd_IID_IMFMediaEventGenerator, (void **)&mf.events)));
    SD_DROP(a);
    if (!unlocked)
      return FALSE;
  }
  if (FAILED(t->lpVtbl->ProcessMessage(t, 2, (ULONG_PTR)mf.manager)))
    return FALSE;
  IUnknown_QueryInterface((IUnknown *)t, &sd_codec, (void **)&mf.codec);
  codec_value(&sd_AVLowLatencyMode, 1);
  codec_value(&sd_AVEncMPVDefaultBPictureCount, 0);
  codec_value(&sd_AVEncCommonRateControlMode, 0);
  codec_value(&sd_AVEncMPVGOPSize, 60);
  if (!set_media(TRUE) || !set_media(FALSE))
    return FALSE;
  // One NV12 surface is safe only if ProcessOutput retires the input.
  // Skip transforms advertising MFT_INPUT_STREAM_HOLDS_BUFFERS.
  SdInputInfo info = {0};
  if (FAILED(t->lpVtbl->GetInputStreamInfo(t, 0, &info)) || (info.flags & 8))
    return FALSE;
  codec_value(&sd_AVEncCommonMeanBitRate, mf.rate);
  if (FAILED(t->lpVtbl->ProcessMessage(t, 0x10000000, 0)) ||
      FAILED(t->lpVtbl->ProcessMessage(t, 0x10000003, 0)))
    return FALSE;
  cache_header();
  return TRUE;
}

static BOOL open_mf(void) {
  if (!(mf.started = start_mf()))
    return FALSE;
  UINT token;
  if (FAILED(api.MFCreateDXGIDeviceManager(&token, &mf.manager)) ||
      FAILED(mf.manager->lpVtbl->ResetDevice(mf.manager, (IUnknown *)mf.dev, token)))
    return FALSE;
  SdType input = {sd_MFMediaType_Video, sd_nv12}, output = {sd_MFMediaType_Video, sd_h264};
  SdActivate **list = NULL;
  UINT32 count = 0;
  if (FAILED(api.MFTEnumEx(sd_MFT_CATEGORY_VIDEO_ENCODER, 0x04 | 0x40, &input, &output, &list, &count)))
    return FALSE;
  for (UINT32 i = 0; i < count; i++) {
    if (!mf.encoder && !activate_mf(list[i]))
      drop_transform();
    SD_DROP(list[i]);
  }
  CoTaskMemFree(list);
  return mf.encoder != NULL;
}

// One outstanding frame. Preserve any additional NeedInput credits observed
// while waiting for HaveOutput. Never block GetEvent, even on a stalled driver.
static BOOL await_event(BOOL input) {
  if (!mf.events)
    return TRUE;
  int64_t deadline = sd_mono_us() + 80000;
  for (unsigned i = 0; i < 128 && sd_mono_us() < deadline; i++) {
    if (input && mf.credits) {
      --mf.credits;
      return TRUE;
    }
    SdEvent *e = NULL;
    HRESULT hr = mf.events->lpVtbl->GetEvent(mf.events, 1, &e);
    if (hr == (HRESULT)0xc00d3e80) {
      Sleep(1);
      continue;
    }
    if (FAILED(hr))
      return FALSE;
    DWORD type = 0;
    HRESULT status = E_FAIL;
    BOOL ok = SUCCEEDED(e->lpVtbl->GetStatus(e, &status)) && SUCCEEDED(status) &&
              SUCCEEDED(e->lpVtbl->GetType(e, &type));
    SD_DROP(e);
    if (!ok)
      return FALSE;
    if (type == 601)
      ++mf.credits;
    if (type == 602)
      return !input;
  }
  return FALSE;
}

static BOOL read_output(SdSample *sample) {
  SdBuffer *buf = NULL;
  if (FAILED(sample->lpVtbl->ConvertToContiguousBuffer(sample, &buf)))
    return FALSE;
  BYTE *p = NULL;
  DWORD n = 0;
  if (SUCCEEDED(buf->lpVtbl->Lock(buf, &p, NULL, &n))) {
    if (n && n <= 32 * 1024 * 1024 && (mf.au = malloc(n))) {
      memcpy(mf.au, p, n);
      mf.length = n;
    }
    buf->lpVtbl->Unlock(buf);
  }
  SD_DROP(buf);
  return mf.au != NULL;
}

static BOOL receive_mf(void) {
  SdTransform *t = mf.encoder;
  for (int attempt = 0; attempt < 2; attempt++) {
    SdInfo info = {0};
    SdOutput out = {0};
    DWORD status = 0;
    if (FAILED(t->lpVtbl->GetOutputStreamInfo(t, 0, &info)))
      return FALSE;
    SdSample *owned = NULL;
    if (!(info.flags & 0x100)) {
      SdBuffer *buf = NULL;
      DWORD size = info.size ? info.size : mf.w * mf.h * 4;
      BOOL ok = size <= 32 * 1024 * 1024 && SUCCEEDED(api.MFCreateSample(&owned)) &&
                SUCCEEDED(api.MFCreateMemoryBuffer(size, &buf)) &&
                SUCCEEDED(owned->lpVtbl->AddBuffer(owned, buf));
      SD_DROP(buf);
      if (!ok) {
        SD_DROP(owned);
        return FALSE;
      }
      out.sample = owned;
    }
    HRESULT hr = t->lpVtbl->ProcessOutput(t, 0, 1, &out, &status);
    BOOL ok = hr == S_OK && !out.status && out.sample && read_output(out.sample);
    SD_DROP(out.events);
    if (out.sample != owned)
      SD_DROP(out.sample);
    SD_DROP(owned);
    if (hr != (HRESULT)0xc00d6d61)
      return ok;
    SdAttr *a = NULL;
    if (FAILED(t->lpVtbl->GetOutputAvailableType(t, 0, 0, &a)))
      return FALSE;
    GUID subtype;
    ok = SUCCEEDED(a->lpVtbl->GetGUID(a, &sd_MF_MT_SUBTYPE, &subtype)) && IsEqualGUID(&subtype, &sd_h264) &&
         SUCCEEDED(t->lpVtbl->SetOutputType(t, 0, a, 0));
    SD_DROP(a);
    if (!ok || !await_event(FALSE))
      return FALSE;
    mf.header_len = 0;
    cache_header();
  }
  return FALSE;
}

static int encode_mf(int64_t mono) {
  uint32_t rate = sd_hw_rate(mf.w, mf.h, target_rate);
  if (mf.rate != rate && codec_value(&sd_AVEncCommonMeanBitRate, rate))
    mf.rate = rate;
  BOOL active = mf.last_frame > 0 && mono - mf.last_frame < 1500000;
  BOOL periodic = mf.last_idr > 0 && mono - mf.last_idr >= (active ? 6000000 : 30000000);
  mf.last_frame = mono;
  if (request_idr || periodic)
    codec_value(&sd_AVEncVideoForceKeyFrame, 1);
  if (!await_event(TRUE) || !blit(&mf.convert, mf.scale.texture))
    return -1;
  SdBuffer *buf = NULL;
  SdSample *sample = NULL;
  BOOL ok = SUCCEEDED(api.MFCreateDXGISurfaceBuffer(&sd_iid_d3d11_texture2d, (IUnknown *)mf.convert.texture,
                                                    0, FALSE, &buf)) &&
            SUCCEEDED(buf->lpVtbl->SetCurrentLength(buf, mf.w * mf.h * 3 / 2)) &&
            SUCCEEDED(api.MFCreateSample(&sample)) && SUCCEEDED(sample->lpVtbl->AddBuffer(sample, buf)) &&
            SUCCEEDED(sample->lpVtbl->SetSampleTime(sample, mono * 10)) &&
            SUCCEEDED(sample->lpVtbl->SetSampleDuration(sample, 1000000)) &&
            SUCCEEDED(mf.encoder->lpVtbl->ProcessInput(mf.encoder, 0, sample, 0));
  SD_DROP(sample);
  SD_DROP(buf);
  if (!ok || !await_event(FALSE) || !receive_mf())
    return -1;
  if (!mf.header_len)
    cache_header();
  if (sd_scan_nals(mf.au, mf.length).idr) {
    mf.last_idr = mono;
    mf.idr_miss = 0;
  } else if (request_idr) {
    finish_frame();
    return ++mf.idr_miss < 3 ? 0 : -1;
  }
  return 1;
}

// Keep an owned, scaled BGRA texture until finish_frame, independent of the
// duplication lease. Only a separate cursor or failed delivery needs its pixels.
static BOOL prepare_mf(UINT w, UINT h, UINT sw, UINT sh) {
  if ((w | h) & 1)
    return FALSE;
  if (mf.dev && dx.device && mf.dev != dx.device)
    close_hw_enc();
  if (mf.dev && (mf.w != w || mf.h != h))
    close_hw_enc();
  if (mf.dev && FAILED(ID3D11Device_GetDeviceRemovedReason(mf.dev)))
    return FALSE;
  if (!mf.dev) {
    if (dx.device) {
      mf.dev = dx.device;
      mf.ctx = dx.context;
      ID3D11Device_AddRef(mf.dev);
      ID3D11DeviceContext_AddRef(mf.ctx);
    } else if (!video_device(NULL, &mf.dev, &mf.ctx))
      return FALSE;
    if (dx.device ? !dx.protected_context : !protect_video_device(mf.dev))
      return FALSE;
    mf.w = w;
    mf.h = h;
    mf.rate = sd_hw_rate(w, h, target_rate);
    if (FAILED(ID3D11Device_QueryInterface(mf.dev, &sd_IID_ID3D11VideoDevice, (void **)&mf.video)) ||
        FAILED(ID3D11DeviceContext_QueryInterface(mf.ctx, &sd_IID_ID3D11VideoContext, (void **)&mf.vc)) ||
        !make_blit(&mf.grid, w, h, 32, 24, DXGI_FORMAT_B8G8R8A8_UNORM, &mf.grid_stage) ||
        !make_blit(&mf.convert, w, h, w, h, DXGI_FORMAT_NV12, NULL) || !open_mf())
      return FALSE;
  }
  if (!mf.scale.texture || (sw && (mf.sw != sw || mf.sh != sh))) {
    drop_blit(&mf.scale);
    SD_DROP(mf.readback);
    mf.sw = sw;
    mf.sh = sh;
    if (!make_blit(&mf.scale, sw ? sw : w, sh ? sh : h, w, h, DXGI_FORMAT_B8G8R8A8_UNORM, &mf.readback))
      return FALSE;
  }
  return !sw || (mf.sw == sw && mf.sh == sh);
}
static BOOL read_pixels(sd_grid *grid, BYTE *dst) {
  ID3D11Texture2D *stage = grid ? mf.grid_stage : mf.readback;
  ID3D11Texture2D *source = grid ? mf.grid.texture : mf.scale.texture;
  ID3D11DeviceContext_CopyResource(mf.ctx, (ID3D11Resource *)stage, (ID3D11Resource *)source);
  D3D11_MAPPED_SUBRESOURCE map;
  if (FAILED(ID3D11DeviceContext_Map(mf.ctx, (ID3D11Resource *)stage, 0, D3D11_MAP_READ, 0, &map)))
    return FALSE;
  if (grid)
    sd_sample_grid(grid, map.pData, map.RowPitch, 32, 24);
  else
    for (UINT y = 0; y < mf.h; y++)
      memcpy(dst + y * mf.w * 4, (BYTE *)map.pData + (size_t)y * map.RowPitch, mf.w * 4);
  ID3D11DeviceContext_Unmap(mf.ctx, (ID3D11Resource *)stage, 0);
  return TRUE;
}

static BOOL encode_dx(ID3D11Texture2D *src, UINT sw, UINT sh, UINT w, UINT h, sd_grid *grid, int64_t mono,
                      BOOL cursor, BYTE *dib) {
  if (!grid || sd_mono_us() < retry_hw)
    return FALSE;
  if (prepare_mf(w, h, sw, sh) && blit(&mf.scale, src)) {
    if (cursor) {
      GdiFlush();
      if (read_pixels(NULL, dib))
        return TRUE;
    } else if (blit(&mf.grid, mf.scale.texture) && read_pixels(grid, NULL)) {
      int rc = encode_mf(mono);
      if (rc >= 0) {
        gpu_frame = rc > 0;
        return gpu_frame;
      }
    }
  }
  fail_mf();
  return FALSE;
}
static void encode_upload(const BYTE *pixels, UINT w, UINT h, int64_t mono) {
  if (prepare_mf(w, h, 0, 0)) {
    ID3D11DeviceContext_UpdateSubresource(mf.ctx, (ID3D11Resource *)mf.scale.texture, 0, NULL, pixels, w * 4,
                                          0);
    if (encode_mf(mono) >= 0)
      return;
  }
  fail_mf();
}

int32_t sd_os_materialize_bgra(uint8_t *dst, int w, int h, int len) {
  return !gpu_frame ||
         ((UINT)w == mf.w && (UINT)h == mf.h && (int64_t)w * h * 4 <= len && read_pixels(NULL, dst));
}

int32_t sd_os_submit_h264(void *session, const uint8_t *sei, int32_t len,
                          int32_t (*push)(void *, const uint8_t *, size_t)) {
  if (!mf.au)
    return -1;
  size_t sn = sei && len > 0 ? (size_t)len : 0;
  size_t capacity = mf.length + mf.header_len + sn;
  BYTE *out = malloc(capacity);
  int idr = 0;
  size_t n = out ? sd_annex_b(out, capacity, mf.au, mf.length, mf.header, mf.header_len, sei, sn, &idr) : 0;
  int32_t rc = n ? push(session, out, n) : -1;
  free(out);
  free(mf.au);
  mf.au = NULL;
  if (!rc)
    sd_hw_submitted(&request_idr, &hw_failures, idr);
  if (rc) {
    sd_hw_failure(&request_idr, &retry_hw, &hw_failures, sd_mono_us(), rc == -3);
    // Keep the texture alive for software fallback. Only the worker tears
    // down MF, on the next request or before leaving its COM apartment.
    mf_reset = rc != -3;
  }
  return rc;
}
#undef SD_DROP
