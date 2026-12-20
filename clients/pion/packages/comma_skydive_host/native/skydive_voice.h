// The voice unit owns both buses so its echo canceller sees the actual playback.
static AudioUnit voice;
int32_t sd_os_voice_processed(void) { return voice != NULL; }
#include "skydive_speaker.h"
static SdSpeaker speaker;
static _Atomic uint64_t route_epoch;
static uint64_t observed_route;
static id wake_listener;
static BOOL routes_watched;
static AudioObjectPropertyAddress routes[] = {
  {kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain},
  {kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain}
};

static OSStatus route_event(AudioObjectID obj, UInt32 count,
    const AudioObjectPropertyAddress *changes, void *ctx) {
  atomic_fetch_add(&route_epoch, 1);
  return noErr;
}

static void watch_routes(BOOL enable) {
  @autoreleasepool {
    if (routes_watched == enable) return;
    routes_watched = enable;
    NSNotificationCenter *center = NSWorkspace.sharedWorkspace.notificationCenter;
    if (enable) {
      wake_listener = [center addObserverForName:NSWorkspaceDidWakeNotification object:nil
        queue:nil usingBlock:^(NSNotification *note) { atomic_fetch_add(&route_epoch, 1); }];
#if !__has_feature(objc_arc)
      [wake_listener retain];
#endif
    } else if (wake_listener) {
      [center removeObserver:wake_listener];
#if !__has_feature(objc_arc)
      [wake_listener release];
#endif
      wake_listener = nil;
    }
    for (int i = 0; i < 2; ++i) {
      if (enable) AudioObjectAddPropertyListener(kAudioObjectSystemObject, &routes[i], route_event, NULL);
      else AudioObjectRemovePropertyListener(kAudioObjectSystemObject, &routes[i], route_event, NULL);
    }
  }
}

int32_t sd_os_route_changed(void) {
  watch_routes(YES);
  uint64_t current = atomic_load(&route_epoch);
  if (current == observed_route) return 0;
  observed_route = current;
  return 3;
}

static OSStatus render_voice(void *ctx, AudioUnitRenderActionFlags *flags,
                             const AudioTimeStamp *time, UInt32 bus, UInt32 n, AudioBufferList *data) {
  if (!data || !data->mNumberBuffers || !data->mBuffers[0].mData ||
      n > data->mBuffers[0].mDataByteSize / sizeof(int16_t)) return kAudio_ParamError;
  int16_t *dst = data->mBuffers[0].mData;
  sd_render(&speaker, dst, n);
  return noErr;
}

static OSStatus capture_voice(void *ctx, AudioUnitRenderActionFlags *flags,
                              const AudioTimeStamp *time, UInt32 bus, UInt32 n, AudioBufferList *data) {
  int16_t pcm[8192];
  if (n > 8192) return kAudioUnitErr_TooManyFramesToProcess;
  AudioBufferList list = {1, {{1, n * 2, pcm}}};
  OSStatus result = AudioUnitRender(voice, flags, time, 1, n, &list);
  if (!result) record_pcm(pcm, n);
  return result;
}

static void stop_voice(void) {
  if (!voice) return;
  AudioOutputUnitStop(voice);
  AudioUnitUninitialize(voice);
  AudioComponentInstanceDispose(voice);
  voice = NULL;
  sd_clear(&speaker);
}

static BOOL start_voice(const AudioStreamBasicDescription *fmt, const char *name) {
  AudioComponentDescription desc = {kAudioUnitType_Output, kAudioUnitSubType_VoiceProcessingIO,
                                    kAudioUnitManufacturer_Apple, 0, 0};
  AudioComponent component = AudioComponentFindNext(NULL, &desc);
  if (!component || AudioComponentInstanceNew(component, &voice)) return NO;
  UInt32 yes = 1;
  AURenderCallbackStruct input = {capture_voice, NULL}, output = {render_voice, NULL};
  if (AudioUnitSetProperty(voice, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &yes, sizeof yes))
    goto fail;
  if (name && *name) {
    CFStringRef wanted = CFStringCreateWithCString(NULL, name, kCFStringEncodingUTF8), uid = NULL;
    if (!wanted) goto fail;
    enumerate_mics(NULL, 0, wanted, &uid);
    CFRelease(wanted);
    if (!uid) goto fail;
    AudioObjectPropertyAddress prop = {kAudioHardwarePropertyTranslateUIDToDevice,
                                      kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof device;
    OSStatus rc = AudioObjectGetPropertyData(kAudioObjectSystemObject, &prop, sizeof uid, &uid, &size, &device);
    CFRelease(uid);
    if (rc || !device || AudioUnitSetProperty(voice, kAudioOutputUnitProperty_CurrentDevice,
        kAudioUnitScope_Global, 1, &device, sizeof device)) goto fail;
  }
  AudioUnitSetProperty(voice, kAUVoiceIOProperty_VoiceProcessingEnableAGC, kAudioUnitScope_Global, 1, &yes, sizeof yes);
  if (AudioUnitSetProperty(voice, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, fmt, sizeof *fmt) ||
      AudioUnitSetProperty(voice, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, fmt, sizeof *fmt) ||
      AudioUnitSetProperty(voice, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 1, &input, sizeof input) ||
      AudioUnitSetProperty(voice, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &output, sizeof output) ||
      AudioUnitInitialize(voice) || AudioOutputUnitStart(voice)) goto fail;
  return YES;
fail:
  stop_voice();
  return NO;
}
