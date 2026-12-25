#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <CoreFoundation/CoreFoundation.h>
#include "../OrangeBeamAudio/OrangeBeamAudio.c"

static int failures = 0;
#define CHECK(cond, msg) do { if (!(cond)) { fprintf(stderr, "FAIL: %s (line %d)\n", msg, __LINE__); failures++; } } while (0)

static OSStatus mock_properties_changed(AudioServerPlugInHostRef host, AudioObjectID objectID,
                                        UInt32 numberAddresses, const AudioObjectPropertyAddress *addresses)
{
    (void)host; (void)objectID; (void)numberAddresses; (void)addresses;
    return noErr;
}

static AudioServerPlugInHostInterface mockHost = {
    .PropertiesChanged = mock_properties_changed,
};

static OSStatus get_u32(AudioObjectID objectID, AudioObjectPropertySelector selector,
                        AudioObjectPropertyScope scope, UInt32 *value)
{
    AudioObjectPropertyAddress address = { selector, scope, kAudioObjectPropertyElementMain };
    UInt32 size = 0;
    OSStatus status = OrangeBeam_GetPropertyData(gDriverRef, objectID, 0, &address, 0, NULL,
                                                 sizeof(*value), &size, value);
    CHECK(status == noErr, "get_u32 status");
    CHECK(size == sizeof(*value), "get_u32 size");
    return status;
}

static OSStatus get_cfstring(AudioObjectID objectID, AudioObjectPropertySelector selector,
                             CFStringRef *value)
{
    AudioObjectPropertyAddress address = { selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 size = 0;
    OSStatus status = OrangeBeam_GetPropertyData(gDriverRef, objectID, 0, &address, 0, NULL,
                                                 sizeof(*value), &size, value);
    CHECK(status == noErr, "get_cfstring status");
    CHECK(size == sizeof(*value), "get_cfstring size");
    return status;
}

static void check_stream_format(AudioObjectID streamID)
{
    AudioObjectPropertyAddress address = { kAudioStreamPropertyPhysicalFormat, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    AudioStreamBasicDescription format;
    UInt32 size = 0;
    OSStatus status = OrangeBeam_GetPropertyData(gDriverRef, streamID, 0, &address, 0, NULL,
                                                 sizeof(format), &size, &format);
    CHECK(status == noErr, "stream format status");
    CHECK(size == sizeof(format), "stream format size");
    CHECK(format.mSampleRate == 48000.0, "stream sample rate");
    CHECK(format.mFormatID == kAudioFormatLinearPCM, "stream format id");
    CHECK(format.mChannelsPerFrame == 2, "stream channels");
    CHECK(format.mBitsPerChannel == 32, "stream bits");
    CHECK(format.mBytesPerFrame == 8, "stream bytes per frame");
}

int main(void)
{
    // Factory contract.
    CHECK(OrangeBeamAudioFactory(NULL, kAudioServerPlugInTypeUUID) == gDriverRef, "factory returns driver ref");
    CFUUIDRef other = CFUUIDCreate(NULL);
    CHECK(OrangeBeamAudioFactory(NULL, other) == NULL, "factory rejects other UUID");
    CFRelease(other);

    CHECK(OrangeBeam_Initialize(gDriverRef, &mockHost) == noErr, "initialize");
    CHECK(gHost == &mockHost, "host stored");
    CHECK(gHostTicksPerFrame > 0.0, "host ticks per frame");

    // Basic property surface.
    AudioObjectPropertyAddress uidAddress = { kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CHECK(OrangeBeam_HasProperty(gDriverRef, kObjectID_Device, 0, &uidAddress), "device has UID");
    CFStringRef uid = NULL;
    get_cfstring(kObjectID_Device, kAudioDevicePropertyDeviceUID, &uid);
    CHECK(uid != NULL && CFStringCompare(uid, CFSTR("OrangeBeam2ch_UID"), 0) == kCFCompareEqualTo, "device UID");
    CFStringRef name = NULL;
    get_cfstring(kObjectID_Device, kAudioObjectPropertyName, &name);
    CHECK(name != NULL && CFStringCompare(name, CFSTR("OrangeBeam 2ch"), 0) == kCFCompareEqualTo, "device name");

    AudioObjectPropertyAddress deviceListAddress = { kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    AudioObjectID deviceID = 0;
    UInt32 size = 0;
    CHECK(OrangeBeam_GetPropertyData(gDriverRef, kObjectID_PlugIn, 0, &deviceListAddress, 0, NULL,
                                     sizeof(deviceID), &size, &deviceID) == noErr, "plugin device list");
    CHECK(deviceID == kObjectID_Device, "plugin device list id");
    CHECK(size == sizeof(deviceID), "plugin device list size");

    Float64 rate = 0;
    AudioObjectPropertyAddress rateAddress = { kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CHECK(OrangeBeam_GetPropertyData(gDriverRef, kObjectID_Device, 0, &rateAddress, 0, NULL,
                                     sizeof(rate), &size, &rate) == noErr, "nominal rate");
    CHECK(rate == 48000.0, "nominal rate value");
    UInt32 zeroPeriod = 0;
    get_u32(kObjectID_Device, kAudioDevicePropertyZeroTimeStampPeriod, kAudioObjectPropertyScopeGlobal, &zeroPeriod);
    CHECK(zeroPeriod == kZeroTimeStampPeriod, "zero period");
    CHECK(zeroPeriod >= 10923, "zero period minimum");

    check_stream_format(kObjectID_Stream_Input);
    check_stream_format(kObjectID_Stream_Output);
    UInt32 direction = 0;
    get_u32(kObjectID_Stream_Input, kAudioStreamPropertyDirection, kAudioObjectPropertyScopeGlobal, &direction);
    CHECK(direction == 1, "input direction");
    get_u32(kObjectID_Stream_Output, kAudioStreamPropertyDirection, kAudioObjectPropertyScopeGlobal, &direction);
    CHECK(direction == 0, "output direction");

    // Stream active is settable and notifies the host.
    AudioObjectPropertyAddress activeAddress = { kAudioStreamPropertyIsActive, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    Boolean settable = false;
    CHECK(OrangeBeam_IsPropertySettable(gDriverRef, kObjectID_Stream_Input, 0, &activeAddress, &settable) == noErr, "active settable query");
    CHECK(settable, "active settable");
    UInt32 active = 0;
    CHECK(OrangeBeam_SetPropertyData(gDriverRef, kObjectID_Stream_Input, 0, &activeAddress, 0, NULL,
                                     sizeof(active), &active) == noErr, "active set");
    get_u32(kObjectID_Stream_Input, kAudioStreamPropertyIsActive, kAudioObjectPropertyScopeGlobal, &active);
    CHECK(active == 0, "active changed");

    // IO contract.
    CHECK(OrangeBeam_StartIO(gDriverRef, kObjectID_Device, 1) == noErr, "start IO");
    CHECK(atomic_load(&gRunningClients) == 1, "running clients");
    Boolean willDo = false, inPlace = false;
    CHECK(OrangeBeam_WillDoIOOperation(gDriverRef, kObjectID_Device, 1, kAudioServerPlugInIOOperationReadInput, &willDo, &inPlace) == noErr, "will read");
    CHECK(willDo && inPlace, "read in place");
    CHECK(OrangeBeam_WillDoIOOperation(gDriverRef, kObjectID_Device, 1, kAudioServerPlugInIOOperationWriteMix, &willDo, &inPlace) == noErr, "will write");
    CHECK(willDo && inPlace, "write in place");
    CHECK(OrangeBeam_WillDoIOOperation(gDriverRef, kObjectID_Device, 1, kAudioServerPlugInIOOperationConvertInput, &willDo, &inPlace) == noErr, "will convert");
    CHECK(!willDo, "convert left to host");

    enum { frames = 4 };
    Float32 out[frames * 2] = { 0.5f, -0.5f, 0.25f, -0.25f, 0.125f, -0.125f, 0.75f, -0.75f };
    Float32 in[frames * 2] = { 0 };
    CHECK(OrangeBeam_DoIOOperation(gDriverRef, kObjectID_Device, kObjectID_Stream_Output, 1,
                                   kAudioServerPlugInIOOperationWriteMix, frames, NULL, out, NULL) == noErr, "write mix");
    CHECK(OrangeBeam_DoIOOperation(gDriverRef, kObjectID_Device, kObjectID_Stream_Input, 1,
                                   kAudioServerPlugInIOOperationReadInput, frames, NULL, in, NULL) == noErr, "read input");
    CHECK(memcmp(out, in, sizeof(out)) == 0, "loopback data matches");

    // Underflow yields silence and resyncs.
    Float32 silence[frames * 2];
    memset(silence, 0x7f, sizeof(silence));
    CHECK(OrangeBeam_DoIOOperation(gDriverRef, kObjectID_Device, kObjectID_Stream_Input, 1,
                                   kAudioServerPlugInIOOperationReadInput, frames, NULL, silence, NULL) == noErr, "read underflow");
    for (size_t i = 0; i < frames * 2; ++i) {
        CHECK(silence[i] == 0.0f, "underflow silence");
    }

    // Overflow does not crash and keeps the newest capacity frames.
    const UInt32 bigFrames = kRingCapacityFrames + 100;
    Float32 *big = calloc(bigFrames * 2, sizeof(Float32));
    CHECK(big != NULL, "big allocation");
    if (big != NULL) {
        for (UInt32 i = 0; i < bigFrames; ++i) {
            big[i * 2] = (Float32)i;
            big[i * 2 + 1] = -(Float32)i;
        }
        CHECK(OrangeBeam_DoIOOperation(gDriverRef, kObjectID_Device, kObjectID_Stream_Output, 1,
                                       kAudioServerPlugInIOOperationWriteMix, bigFrames, NULL, big, NULL) == noErr, "write overflow");
        Float32 first[2] = { 0 };
        CHECK(OrangeBeam_DoIOOperation(gDriverRef, kObjectID_Device, kObjectID_Stream_Input, 1,
                                       kAudioServerPlugInIOOperationReadInput, 1, NULL, first, NULL) == noErr, "read overflow");
        CHECK(first[0] == (Float32)(bigFrames - kMaxBufferedFrames), "overflow keeps newest frame");
        free(big);
    }

    // Zero timestamp advances by the period and never runs ahead of now.
    Float64 sampleTime = 0;
    UInt64 hostTime = 0, seed = 0;
    CHECK(OrangeBeam_GetZeroTimeStamp(gDriverRef, kObjectID_Device, 1, &sampleTime, &hostTime, &seed) == noErr, "zero timestamp");
    CHECK(seed == 1, "zero timestamp seed");
    CHECK(fmod(sampleTime, (Float64)kZeroTimeStampPeriod) == 0.0, "zero timestamp aligned");
    CHECK(hostTime <= mach_absolute_time(), "zero timestamp host time not future");
    usleep(400000);
    Float64 laterSample = 0;
    UInt64 laterHost = 0, laterSeed = 0;
    CHECK(OrangeBeam_GetZeroTimeStamp(gDriverRef, kObjectID_Device, 1, &laterSample, &laterHost, &laterSeed) == noErr, "zero timestamp later");
    CHECK(laterSample >= sampleTime + (Float64)kZeroTimeStampPeriod, "zero timestamp advances");
    CHECK(laterHost <= mach_absolute_time(), "zero timestamp later host not future");

    CHECK(OrangeBeam_StopIO(gDriverRef, kObjectID_Device, 1) == noErr, "stop IO");
    CHECK(atomic_load(&gRunningClients) == 0, "running clients stopped");

    if (failures == 0) {
        printf("PASS OrangeBeamAudio driver contract and loopback tests\n");
        return 0;
    }
    fprintf(stderr, "%d failures\n", failures);
    return 1;
}
