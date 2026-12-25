// OrangeBeamAudio.c
// A small, self-contained AudioServerPlugIn loopback device for Orange Beam.
// It exposes a stereo 48 kHz float32 device ("OrangeBeam 2ch") whose output
// stream is copied to its input stream, so voice tools can select it as a
// microphone while Orange Beam plays decoded speech into it.
//
// This implementation is original code written for Orange Beam and is
// distributed under the project's MIT license. It uses only Apple's public
// AudioServerPlugIn API.

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>

#pragma mark - Identity

#define kDriverBundleID "io.github.woyin.orangebeam.audio"
#define kBoxUID         "OrangeBeamBox_UID"
#define kDeviceUID      "OrangeBeam2ch_UID"
#define kDeviceModelUID "OrangeBeam2ch_ModelUID"
#define kDeviceName     "OrangeBeam 2ch"
#define kManufacturer   "Orange Beam"
#define kBoxName        "OrangeBeam Box"

enum {
    kObjectID_PlugIn       = kAudioObjectPlugInObject,
    kObjectID_Box          = 2,
    kObjectID_Device       = 3,
    kObjectID_Stream_Input = 4,
    kObjectID_Stream_Output = 5,
};

static const Float64 kSampleRate = 48000.0;
static const UInt32 kZeroTimeStampPeriod = 16384;
#define kRingCapacityFrames 16384U // power of two
#define kRingMask (kRingCapacityFrames - 1U)
// Keep the loopback delay low when an input client starts after the output
// stream has been running for a while. The reader drops older backlog down
// to this many frames (or two IO buffers, whichever is larger).
#define kMaxBufferedFrames 2048U

#pragma mark - State

static pthread_mutex_t gStateMutex = PTHREAD_MUTEX_INITIALIZER;
static _Atomic uint32_t gRefCount = 1;
static AudioServerPlugInHostRef gHost = NULL;

static _Atomic uint32_t gRunningClients = 0;
static _Atomic uint64_t gAnchorHostTime = 0;
static _Atomic uint64_t gClockSeed = 0;
static Float64 gHostTicksPerFrame = 0.0;

static _Atomic uint32_t gInputStreamActive = 1;
static _Atomic uint32_t gOutputStreamActive = 1;

// Interleaved stereo float32 ring buffer. One writer (WriteMix) and one reader
// (ReadInput) on the device's IO thread. Indices are monotonically increasing
// frame counters; the buffer position is index & kRingMask.
static Float32 gRing[kRingCapacityFrames * 2];
static _Atomic uint64_t gWriteFrames = 0;
static _Atomic uint64_t gReadFrames = 0;

#pragma mark - Helpers

static inline OSStatus require_size(UInt32 inDataSize, UInt32 needed)
{
    return inDataSize >= needed ? noErr : kAudioHardwareBadPropertySizeError;
}

static inline void write_u32(void *outData, UInt32 *outDataSize, UInt32 value)
{
    *(UInt32 *)outData = value;
    *outDataSize = sizeof(UInt32);
}

static inline void write_f64(void *outData, UInt32 *outDataSize, Float64 value)
{
    *(Float64 *)outData = value;
    *outDataSize = sizeof(Float64);
}

static inline void write_string(void *outData, UInt32 *outDataSize, CFStringRef value)
{
    *(CFStringRef *)outData = value;
    *outDataSize = sizeof(CFStringRef);
}

static AudioStreamBasicDescription stream_format(void)
{
    AudioStreamBasicDescription format;
    memset(&format, 0, sizeof(format));
    format.mSampleRate = kSampleRate;
    format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    format.mBytesPerPacket = 8;
    format.mFramesPerPacket = 1;
    format.mBytesPerFrame = 8;
    format.mChannelsPerFrame = 2;
    format.mBitsPerChannel = 32;
    return format;
}

static void ring_reset(void)
{
    memset(gRing, 0, sizeof(gRing));
    atomic_store_explicit(&gWriteFrames, 0, memory_order_relaxed);
    atomic_store_explicit(&gReadFrames, 0, memory_order_relaxed);
}

#pragma mark - Driver Interface

static HRESULT OrangeBeam_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface);
static ULONG OrangeBeam_AddRef(void *inDriver);
static ULONG OrangeBeam_Release(void *inDriver);
static OSStatus OrangeBeam_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus OrangeBeam_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo *inClientInfo, AudioObjectID *outDeviceObjectID);
static OSStatus OrangeBeam_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
static OSStatus OrangeBeam_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo);
static OSStatus OrangeBeam_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo *inClientInfo);
static OSStatus OrangeBeam_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo);
static OSStatus OrangeBeam_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void *inChangeInfo);
static Boolean OrangeBeam_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress);
static OSStatus OrangeBeam_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, Boolean *outIsSettable);
static OSStatus OrangeBeam_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 *outDataSize);
static OSStatus OrangeBeam_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, UInt32 *outDataSize, void *outData);
static OSStatus OrangeBeam_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress, UInt32 inQualifierDataSize, const void *inQualifierData, UInt32 inDataSize, const void *inData);
static OSStatus OrangeBeam_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus OrangeBeam_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus OrangeBeam_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed);
static OSStatus OrangeBeam_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean *outWillDo, Boolean *outWillDoInPlace);
static OSStatus OrangeBeam_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo);
static OSStatus OrangeBeam_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo, void *ioMainBuffer, void *ioSecondaryBuffer);
static OSStatus OrangeBeam_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo);

static AudioServerPlugInDriverInterface gInterface = {
    NULL,
    OrangeBeam_QueryInterface,
    OrangeBeam_AddRef,
    OrangeBeam_Release,
    OrangeBeam_Initialize,
    OrangeBeam_CreateDevice,
    OrangeBeam_DestroyDevice,
    OrangeBeam_AddDeviceClient,
    OrangeBeam_RemoveDeviceClient,
    OrangeBeam_PerformDeviceConfigurationChange,
    OrangeBeam_AbortDeviceConfigurationChange,
    OrangeBeam_HasProperty,
    OrangeBeam_IsPropertySettable,
    OrangeBeam_GetPropertyDataSize,
    OrangeBeam_GetPropertyData,
    OrangeBeam_SetPropertyData,
    OrangeBeam_StartIO,
    OrangeBeam_StopIO,
    OrangeBeam_GetZeroTimeStamp,
    OrangeBeam_WillDoIOOperation,
    OrangeBeam_BeginIOOperation,
    OrangeBeam_DoIOOperation,
    OrangeBeam_EndIOOperation,
};

static AudioServerPlugInDriverInterface *gInterfacePtr = &gInterface;
static AudioServerPlugInDriverRef gDriverRef = &gInterfacePtr;

__attribute__((visibility("default")))
void *OrangeBeamAudioFactory(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID);

// The CFPlugIn factory entry point. Keep the spelling in Info.plist and here
// in sync.
__attribute__((visibility("default")))
void *OrangeBeamAudioFactory(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID)
{
    (void)inAllocator;
    if (inRequestedTypeUUID != NULL && CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
        return gDriverRef;
    }
    return NULL;
}

static HRESULT OrangeBeam_QueryInterface(void *inDriver, REFIID inUUID, LPVOID *outInterface)
{
    if (inDriver != gDriverRef || outInterface == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    CFUUIDRef requested = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (requested == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    HRESULT result = E_NOINTERFACE;
    if (CFEqual(requested, IUnknownUUID) || CFEqual(requested, kAudioServerPlugInDriverInterfaceUUID)) {
        atomic_fetch_add_explicit(&gRefCount, 1, memory_order_relaxed);
        *outInterface = gDriverRef;
        result = S_OK;
    }
    CFRelease(requested);
    return result;
}

static ULONG OrangeBeam_AddRef(void *inDriver)
{
    if (inDriver != gDriverRef) {
        return 0;
    }
    return atomic_fetch_add_explicit(&gRefCount, 1, memory_order_relaxed) + 1;
}

static ULONG OrangeBeam_Release(void *inDriver)
{
    if (inDriver != gDriverRef) {
        return 0;
    }
    uint32_t previous = atomic_load_explicit(&gRefCount, memory_order_relaxed);
    while (previous > 0) {
        if (atomic_compare_exchange_weak_explicit(&gRefCount, &previous, previous - 1,
                                                  memory_order_relaxed, memory_order_relaxed)) {
            return previous - 1;
        }
    }
    return 0;
}

static OSStatus OrangeBeam_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost)
{
    if (inDriver != gDriverRef) {
        return kAudioHardwareBadObjectError;
    }
    gHost = inHost;
    struct mach_timebase_info timebase;
    mach_timebase_info(&timebase);
    if (timebase.numer != 0) {
        Float64 hostClockFrequency = ((Float64)timebase.denom / (Float64)timebase.numer) * 1000000000.0;
        gHostTicksPerFrame = hostClockFrequency / kSampleRate;
    }
    if (gHostTicksPerFrame <= 0.0) {
        gHostTicksPerFrame = 1.0;
    }
    ring_reset();
    return noErr;
}

static OSStatus OrangeBeam_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription,
                                        const AudioServerPlugInClientInfo *inClientInfo, AudioObjectID *outDeviceObjectID)
{
    (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    return inDriver == gDriverRef ? kAudioHardwareUnsupportedOperationError : kAudioHardwareBadObjectError;
}

static OSStatus OrangeBeam_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID)
{
    (void)inDeviceObjectID;
    return inDriver == gDriverRef ? kAudioHardwareUnsupportedOperationError : kAudioHardwareBadObjectError;
}

static OSStatus OrangeBeam_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                           const AudioServerPlugInClientInfo *inClientInfo)
{
    (void)inClientInfo;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    return inDeviceObjectID == kObjectID_Device ? noErr : kAudioHardwareBadObjectError;
}

static OSStatus OrangeBeam_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                              const AudioServerPlugInClientInfo *inClientInfo)
{
    (void)inClientInfo;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    return inDeviceObjectID == kObjectID_Device ? noErr : kAudioHardwareBadObjectError;
}

static OSStatus OrangeBeam_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                                            UInt64 inChangeAction, void *inChangeInfo)
{
    (void)inChangeAction; (void)inChangeInfo;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    return inDeviceObjectID == kObjectID_Device ? noErr : kAudioHardwareBadObjectError;
}

static OSStatus OrangeBeam_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                                          UInt64 inChangeAction, void *inChangeInfo)
{
    (void)inChangeAction; (void)inChangeInfo;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    return inDeviceObjectID == kObjectID_Device ? noErr : kAudioHardwareBadObjectError;
}

#pragma mark - Property Queries

static Boolean has_property_for_object(AudioObjectID inObjectID, const AudioObjectPropertyAddress *address)
{
    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (address->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyManufacturer:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioPlugInPropertyBundleID:
                case kAudioPlugInPropertyBoxList:
                case kAudioPlugInPropertyTranslateUIDToBox:
                case kAudioPlugInPropertyDeviceList:
                case kAudioPlugInPropertyTranslateUIDToDevice:
                case kAudioPlugInPropertyResourceBundle:
                    return true;
                default:
                    return false;
            }
        case kObjectID_Box:
            switch (address->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyName:
                case kAudioObjectPropertyModelName:
                case kAudioObjectPropertyManufacturer:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioObjectPropertyIdentify:
                case kAudioObjectPropertySerialNumber:
                case kAudioObjectPropertyFirmwareVersion:
                case kAudioBoxPropertyBoxUID:
                case kAudioBoxPropertyTransportType:
                case kAudioBoxPropertyHasAudio:
                case kAudioBoxPropertyHasVideo:
                case kAudioBoxPropertyHasMIDI:
                case kAudioBoxPropertyIsProtected:
                case kAudioBoxPropertyAcquired:
                case kAudioBoxPropertyAcquisitionFailed:
                case kAudioBoxPropertyDeviceList:
                    return true;
                default:
                    return false;
            }
        case kObjectID_Device:
            switch (address->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyName:
                case kAudioObjectPropertyManufacturer:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioObjectPropertyControlList:
                case kAudioDevicePropertyDeviceUID:
                case kAudioDevicePropertyModelUID:
                case kAudioDevicePropertyTransportType:
                case kAudioDevicePropertyRelatedDevices:
                case kAudioDevicePropertyClockDomain:
                case kAudioDevicePropertyDeviceIsAlive:
                case kAudioDevicePropertyDeviceIsRunning:
                case kAudioDevicePropertyStreams:
                case kAudioDevicePropertyNominalSampleRate:
                case kAudioDevicePropertyAvailableNominalSampleRates:
                case kAudioDevicePropertyIsHidden:
                case kAudioDevicePropertyZeroTimeStampPeriod:
                case kAudioDevicePropertyClockAlgorithm:
                case kAudioDevicePropertyClockIsStable:
                    return true;
                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                case kAudioDevicePropertyLatency:
                case kAudioDevicePropertySafetyOffset:
                case kAudioDevicePropertyPreferredChannelsForStereo:
                case kAudioDevicePropertyPreferredChannelLayout:
                    return address->mScope == kAudioObjectPropertyScopeInput ||
                           address->mScope == kAudioObjectPropertyScopeOutput;
                default:
                    return false;
            }
        case kObjectID_Stream_Input:
        case kObjectID_Stream_Output:
            switch (address->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyOwnedObjects:
                case kAudioStreamPropertyIsActive:
                case kAudioStreamPropertyDirection:
                case kAudioStreamPropertyTerminalType:
                case kAudioStreamPropertyStartingChannel:
                case kAudioStreamPropertyLatency:
                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat:
                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats:
                    return true;
                default:
                    return false;
            }
        default:
            return false;
    }
}

static Boolean OrangeBeam_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                      pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress)
{
    (void)inClientProcessID;
    if (inDriver != gDriverRef || inAddress == NULL) return false;
    return has_property_for_object(inObjectID, inAddress);
}

static OSStatus OrangeBeam_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                              pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
                                              Boolean *outIsSettable)
{
    (void)inClientProcessID;
    if (inDriver != gDriverRef || inAddress == NULL || outIsSettable == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!has_property_for_object(inObjectID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }
    *outIsSettable = false;
    if ((inObjectID == kObjectID_Stream_Input || inObjectID == kObjectID_Stream_Output) &&
        inAddress->mSelector == kAudioStreamPropertyIsActive) {
        *outIsSettable = true;
    }
    if (inObjectID == kObjectID_Box && inAddress->mSelector == kAudioBoxPropertyAcquired) {
        *outIsSettable = true;
    }
    return noErr;
}

static OSStatus OrangeBeam_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                               pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
                                               UInt32 inQualifierDataSize, const void *inQualifierData,
                                               UInt32 *outDataSize)
{
    (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (inDriver != gDriverRef || inAddress == NULL || outDataSize == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!has_property_for_object(inObjectID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }
    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioPlugInPropertyBundleID:
                case kAudioObjectPropertyManufacturer:
                case kAudioPlugInPropertyResourceBundle:
                    *outDataSize = sizeof(CFStringRef);
                    return noErr;
                case kAudioObjectPropertyOwner:
                case kAudioPlugInPropertyTranslateUIDToBox:
                case kAudioPlugInPropertyTranslateUIDToDevice:
                    *outDataSize = sizeof(AudioObjectID);
                    return noErr;
                case kAudioObjectPropertyOwnedObjects:
                    *outDataSize = 2 * sizeof(AudioObjectID);
                    return noErr;
                case kAudioPlugInPropertyBoxList:
                case kAudioPlugInPropertyDeviceList:
                    *outDataSize = sizeof(AudioObjectID);
                    return noErr;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }
        case kObjectID_Box:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                    *outDataSize = sizeof(AudioClassID);
                    return noErr;
                case kAudioObjectPropertyOwner:
                case kAudioObjectPropertyIdentify:
                case kAudioBoxPropertyTransportType:
                case kAudioBoxPropertyHasAudio:
                case kAudioBoxPropertyHasVideo:
                case kAudioBoxPropertyHasMIDI:
                case kAudioBoxPropertyIsProtected:
                case kAudioBoxPropertyAcquired:
                case kAudioBoxPropertyAcquisitionFailed:
                    *outDataSize = sizeof(UInt32);
                    return noErr;
                case kAudioObjectPropertyName:
                case kAudioObjectPropertyModelName:
                case kAudioObjectPropertyManufacturer:
                case kAudioObjectPropertySerialNumber:
                case kAudioObjectPropertyFirmwareVersion:
                case kAudioBoxPropertyBoxUID:
                    *outDataSize = sizeof(CFStringRef);
                    return noErr;
                case kAudioObjectPropertyOwnedObjects:
                    *outDataSize = 0;
                    return noErr;
                case kAudioBoxPropertyDeviceList:
                    *outDataSize = sizeof(AudioObjectID);
                    return noErr;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }
        case kObjectID_Device:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                case kAudioDevicePropertyTransportType:
                case kAudioDevicePropertyClockDomain:
                case kAudioDevicePropertyDeviceIsAlive:
                case kAudioDevicePropertyDeviceIsRunning:
                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                case kAudioDevicePropertyLatency:
                case kAudioDevicePropertySafetyOffset:
                case kAudioDevicePropertyIsHidden:
                case kAudioDevicePropertyZeroTimeStampPeriod:
                case kAudioDevicePropertyClockAlgorithm:
                case kAudioDevicePropertyClockIsStable:
                    *outDataSize = sizeof(UInt32);
                    return noErr;
                case kAudioObjectPropertyOwner:
                case kAudioDevicePropertyRelatedDevices:
                    *outDataSize = sizeof(AudioObjectID);
                    return noErr;
                case kAudioObjectPropertyName:
                case kAudioObjectPropertyManufacturer:
                case kAudioDevicePropertyDeviceUID:
                case kAudioDevicePropertyModelUID:
                    *outDataSize = sizeof(CFStringRef);
                    return noErr;
                case kAudioObjectPropertyOwnedObjects:
                case kAudioDevicePropertyStreams:
                    if (inAddress->mScope == kAudioObjectPropertyScopeGlobal) {
                        *outDataSize = 2 * sizeof(AudioObjectID);
                    } else if (inAddress->mScope == kAudioObjectPropertyScopeInput ||
                               inAddress->mScope == kAudioObjectPropertyScopeOutput) {
                        *outDataSize = sizeof(AudioObjectID);
                    } else {
                        *outDataSize = 0;
                    }
                    return noErr;
                case kAudioObjectPropertyControlList:
                    *outDataSize = 0;
                    return noErr;
                case kAudioDevicePropertyNominalSampleRate:
                    *outDataSize = sizeof(Float64);
                    return noErr;
                case kAudioDevicePropertyAvailableNominalSampleRates:
                    *outDataSize = sizeof(AudioValueRange);
                    return noErr;
                case kAudioDevicePropertyPreferredChannelsForStereo:
                    *outDataSize = 2 * sizeof(UInt32);
                    return noErr;
                case kAudioDevicePropertyPreferredChannelLayout:
                    *outDataSize = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) +
                                            2 * sizeof(AudioChannelDescription));
                    return noErr;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }
        case kObjectID_Stream_Input:
        case kObjectID_Stream_Output:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                case kAudioObjectPropertyClass:
                    *outDataSize = sizeof(AudioClassID);
                    return noErr;
                case kAudioObjectPropertyOwner:
                case kAudioStreamPropertyIsActive:
                case kAudioStreamPropertyDirection:
                case kAudioStreamPropertyTerminalType:
                case kAudioStreamPropertyStartingChannel:
                case kAudioStreamPropertyLatency:
                    *outDataSize = sizeof(UInt32);
                    return noErr;
                case kAudioObjectPropertyOwnedObjects:
                    *outDataSize = 0;
                    return noErr;
                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat:
                    *outDataSize = sizeof(AudioStreamBasicDescription);
                    return noErr;
                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats:
                    *outDataSize = sizeof(AudioStreamRangedDescription);
                    return noErr;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }
        default:
            return kAudioHardwareBadObjectError;
    }
}

static OSStatus OrangeBeam_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                           pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
                                           UInt32 inQualifierDataSize, const void *inQualifierData,
                                           UInt32 inDataSize, UInt32 *outDataSize, void *outData)
{
    (void)inClientProcessID;
    if (inDriver != gDriverRef || inAddress == NULL || outDataSize == NULL || outData == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!has_property_for_object(inObjectID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }
    switch (inObjectID) {
        case kObjectID_PlugIn:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (require_size(inDataSize, sizeof(AudioClassID)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, kAudioObjectClassID);
                    return noErr;
                case kAudioObjectPropertyClass:
                    if (require_size(inDataSize, sizeof(AudioClassID)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, kAudioPlugInClassID);
                    return noErr;
                case kAudioObjectPropertyOwner:
                    if (require_size(inDataSize, sizeof(AudioObjectID)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, kAudioObjectUnknown);
                    return noErr;
                case kAudioObjectPropertyManufacturer:
                    if (require_size(inDataSize, sizeof(CFStringRef)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_string(outData, outDataSize, CFSTR(kManufacturer));
                    return noErr;
                case kAudioPlugInPropertyBundleID:
                    if (require_size(inDataSize, sizeof(CFStringRef)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_string(outData, outDataSize, CFSTR(kDriverBundleID));
                    return noErr;
                case kAudioObjectPropertyOwnedObjects: {
                    if (require_size(inDataSize, sizeof(AudioObjectID)) != noErr) return kAudioHardwareBadPropertySizeError;
                    UInt32 count = inDataSize / (UInt32)sizeof(AudioObjectID);
                    if (count > 2) count = 2;
                    AudioObjectID *ids = (AudioObjectID *)outData;
                    if (count > 0) ids[0] = kObjectID_Box;
                    if (count > 1) ids[1] = kObjectID_Device;
                    *outDataSize = count * (UInt32)sizeof(AudioObjectID);
                    return noErr;
                }
                case kAudioPlugInPropertyBoxList:
                    if (require_size(inDataSize, sizeof(AudioObjectID)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, kObjectID_Box);
                    return noErr;
                case kAudioPlugInPropertyDeviceList:
                    if (require_size(inDataSize, sizeof(AudioObjectID)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, kObjectID_Device);
                    return noErr;
                case kAudioPlugInPropertyTranslateUIDToBox:
                case kAudioPlugInPropertyTranslateUIDToDevice: {
                    if (inQualifierData == NULL || inQualifierDataSize != sizeof(CFStringRef)) {
                        return kAudioHardwareBadPropertySizeError;
                    }
                    if (require_size(inDataSize, sizeof(AudioObjectID)) != noErr) return kAudioHardwareBadPropertySizeError;
                    CFStringRef uid = *(const CFStringRef *)inQualifierData;
                    CFStringRef expected = (inAddress->mSelector == kAudioPlugInPropertyTranslateUIDToBox)
                        ? CFSTR(kBoxUID) : CFSTR(kDeviceUID);
                    AudioObjectID result = kAudioObjectUnknown;
                    if (uid != NULL && CFStringCompare(uid, expected, 0) == kCFCompareEqualTo) {
                        result = (inAddress->mSelector == kAudioPlugInPropertyTranslateUIDToBox)
                            ? kObjectID_Box : kObjectID_Device;
                    }
                    write_u32(outData, outDataSize, result);
                    return noErr;
                }
                case kAudioPlugInPropertyResourceBundle:
                    if (require_size(inDataSize, sizeof(CFStringRef)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_string(outData, outDataSize, CFSTR(""));
                    return noErr;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }
        case kObjectID_Box:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (require_size(inDataSize, sizeof(AudioClassID)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, kAudioObjectClassID);
                    return noErr;
                case kAudioObjectPropertyClass:
                    if (require_size(inDataSize, sizeof(AudioClassID)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, kAudioBoxClassID);
                    return noErr;
                case kAudioObjectPropertyOwner:
                    if (require_size(inDataSize, sizeof(AudioObjectID)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, kObjectID_PlugIn);
                    return noErr;
                case kAudioObjectPropertyName:
                    if (require_size(inDataSize, sizeof(CFStringRef)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_string(outData, outDataSize, CFSTR(kBoxName));
                    return noErr;
                case kAudioObjectPropertyModelName:
                    if (require_size(inDataSize, sizeof(CFStringRef)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_string(outData, outDataSize, CFSTR(kDeviceName));
                    return noErr;
                case kAudioObjectPropertyManufacturer:
                    if (require_size(inDataSize, sizeof(CFStringRef)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_string(outData, outDataSize, CFSTR(kManufacturer));
                    return noErr;
                case kAudioObjectPropertySerialNumber:
                    if (require_size(inDataSize, sizeof(CFStringRef)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_string(outData, outDataSize, CFSTR("OrangeBeamAudio-1"));
                    return noErr;
                case kAudioObjectPropertyFirmwareVersion:
                    if (require_size(inDataSize, sizeof(CFStringRef)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_string(outData, outDataSize, CFSTR("1.0.0"));
                    return noErr;
                case kAudioBoxPropertyBoxUID:
                    if (require_size(inDataSize, sizeof(CFStringRef)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_string(outData, outDataSize, CFSTR(kBoxUID));
                    return noErr;
                case kAudioObjectPropertyIdentify:
                    if (require_size(inDataSize, sizeof(UInt32)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, 0);
                    return noErr;
                case kAudioObjectPropertyOwnedObjects:
                    *outDataSize = 0;
                    return noErr;
                case kAudioBoxPropertyTransportType:
                    if (require_size(inDataSize, sizeof(UInt32)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, kAudioDeviceTransportTypeVirtual);
                    return noErr;
                case kAudioBoxPropertyHasAudio:
                    if (require_size(inDataSize, sizeof(UInt32)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, 1);
                    return noErr;
                case kAudioBoxPropertyHasVideo:
                case kAudioBoxPropertyHasMIDI:
                case kAudioBoxPropertyIsProtected:
                case kAudioBoxPropertyAcquisitionFailed:
                    if (require_size(inDataSize, sizeof(UInt32)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, 0);
                    return noErr;
                case kAudioBoxPropertyAcquired:
                    if (require_size(inDataSize, sizeof(UInt32)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, 1);
                    return noErr;
                case kAudioBoxPropertyDeviceList:
                    if (require_size(inDataSize, sizeof(AudioObjectID)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, kObjectID_Device);
                    return noErr;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }
        case kObjectID_Device:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (require_size(inDataSize, sizeof(AudioClassID)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, kAudioObjectClassID);
                    return noErr;
                case kAudioObjectPropertyClass:
                    if (require_size(inDataSize, sizeof(AudioClassID)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, kAudioDeviceClassID);
                    return noErr;
                case kAudioObjectPropertyOwner:
                    if (require_size(inDataSize, sizeof(AudioObjectID)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, kObjectID_PlugIn);
                    return noErr;
                case kAudioObjectPropertyName:
                    if (require_size(inDataSize, sizeof(CFStringRef)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_string(outData, outDataSize, CFSTR(kDeviceName));
                    return noErr;
                case kAudioObjectPropertyManufacturer:
                    if (require_size(inDataSize, sizeof(CFStringRef)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_string(outData, outDataSize, CFSTR(kManufacturer));
                    return noErr;
                case kAudioObjectPropertyOwnedObjects: {
                    if (require_size(inDataSize, sizeof(AudioObjectID)) != noErr) return kAudioHardwareBadPropertySizeError;
                    UInt32 maxCount = inDataSize / (UInt32)sizeof(AudioObjectID);
                    AudioObjectID ids[2];
                    UInt32 count = 0;
                    if (inAddress->mScope == kAudioObjectPropertyScopeGlobal) {
                        ids[count++] = kObjectID_Stream_Input;
                        ids[count++] = kObjectID_Stream_Output;
                    } else if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        ids[count++] = kObjectID_Stream_Input;
                    } else if (inAddress->mScope == kAudioObjectPropertyScopeOutput) {
                        ids[count++] = kObjectID_Stream_Output;
                    }
                    if (count > maxCount) count = maxCount;
                    for (UInt32 i = 0; i < count; ++i) ((AudioObjectID *)outData)[i] = ids[i];
                    *outDataSize = count * (UInt32)sizeof(AudioObjectID);
                    return noErr;
                }
                case kAudioObjectPropertyControlList:
                    *outDataSize = 0;
                    return noErr;
                case kAudioDevicePropertyDeviceUID:
                    if (require_size(inDataSize, sizeof(CFStringRef)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_string(outData, outDataSize, CFSTR(kDeviceUID));
                    return noErr;
                case kAudioDevicePropertyModelUID:
                    if (require_size(inDataSize, sizeof(CFStringRef)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_string(outData, outDataSize, CFSTR(kDeviceModelUID));
                    return noErr;
                case kAudioDevicePropertyTransportType:
                    if (require_size(inDataSize, sizeof(UInt32)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, kAudioDeviceTransportTypeVirtual);
                    return noErr;
                case kAudioDevicePropertyRelatedDevices:
                    if (require_size(inDataSize, sizeof(AudioObjectID)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, kObjectID_Device);
                    return noErr;
                case kAudioDevicePropertyClockDomain:
                    if (require_size(inDataSize, sizeof(UInt32)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, 0);
                    return noErr;
                case kAudioDevicePropertyDeviceIsAlive:
                    if (require_size(inDataSize, sizeof(UInt32)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, 1);
                    return noErr;
                case kAudioDevicePropertyDeviceIsRunning:
                    if (require_size(inDataSize, sizeof(UInt32)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, atomic_load_explicit(&gRunningClients, memory_order_relaxed) > 0 ? 1 : 0);
                    return noErr;
                case kAudioDevicePropertyDeviceCanBeDefaultDevice:
                case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
                    if (require_size(inDataSize, sizeof(UInt32)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, 1);
                    return noErr;
                case kAudioDevicePropertyLatency:
                case kAudioDevicePropertySafetyOffset:
                    if (require_size(inDataSize, sizeof(UInt32)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, 0);
                    return noErr;
                case kAudioDevicePropertyStreams: {
                    if (require_size(inDataSize, sizeof(AudioObjectID)) != noErr) return kAudioHardwareBadPropertySizeError;
                    UInt32 maxCount = inDataSize / (UInt32)sizeof(AudioObjectID);
                    AudioObjectID ids[2];
                    UInt32 count = 0;
                    if (inAddress->mScope == kAudioObjectPropertyScopeGlobal) {
                        ids[count++] = kObjectID_Stream_Input;
                        ids[count++] = kObjectID_Stream_Output;
                    } else if (inAddress->mScope == kAudioObjectPropertyScopeInput) {
                        ids[count++] = kObjectID_Stream_Input;
                    } else if (inAddress->mScope == kAudioObjectPropertyScopeOutput) {
                        ids[count++] = kObjectID_Stream_Output;
                    }
                    if (count > maxCount) count = maxCount;
                    for (UInt32 i = 0; i < count; ++i) ((AudioObjectID *)outData)[i] = ids[i];
                    *outDataSize = count * (UInt32)sizeof(AudioObjectID);
                    return noErr;
                }
                case kAudioDevicePropertyNominalSampleRate:
                    if (require_size(inDataSize, sizeof(Float64)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_f64(outData, outDataSize, kSampleRate);
                    return noErr;
                case kAudioDevicePropertyAvailableNominalSampleRates: {
                    if (require_size(inDataSize, sizeof(AudioValueRange)) != noErr) return kAudioHardwareBadPropertySizeError;
                    AudioValueRange *range = (AudioValueRange *)outData;
                    range->mMinimum = kSampleRate;
                    range->mMaximum = kSampleRate;
                    *outDataSize = sizeof(AudioValueRange);
                    return noErr;
                }
                case kAudioDevicePropertyIsHidden:
                    if (require_size(inDataSize, sizeof(UInt32)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, 0);
                    return noErr;
                case kAudioDevicePropertyPreferredChannelsForStereo:
                    if (require_size(inDataSize, 2 * sizeof(UInt32)) != noErr) return kAudioHardwareBadPropertySizeError;
                    ((UInt32 *)outData)[0] = 1;
                    ((UInt32 *)outData)[1] = 2;
                    *outDataSize = 2 * sizeof(UInt32);
                    return noErr;
                case kAudioDevicePropertyPreferredChannelLayout: {
                    UInt32 size = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) +
                                           2 * sizeof(AudioChannelDescription));
                    if (require_size(inDataSize, size) != noErr) return kAudioHardwareBadPropertySizeError;
                    AudioChannelLayout *layout = (AudioChannelLayout *)outData;
                    memset(layout, 0, size);
                    layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
                    layout->mNumberChannelDescriptions = 2;
                    layout->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
                    layout->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
                    *outDataSize = size;
                    return noErr;
                }
                case kAudioDevicePropertyZeroTimeStampPeriod:
                    if (require_size(inDataSize, sizeof(UInt32)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, kZeroTimeStampPeriod);
                    return noErr;
                case kAudioDevicePropertyClockAlgorithm:
                    if (require_size(inDataSize, sizeof(UInt32)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, kAudioDeviceClockAlgorithmRaw);
                    return noErr;
                case kAudioDevicePropertyClockIsStable:
                    if (require_size(inDataSize, sizeof(UInt32)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, 1);
                    return noErr;
                default:
                    return kAudioHardwareUnknownPropertyError;
            }
        case kObjectID_Stream_Input:
        case kObjectID_Stream_Output:
            switch (inAddress->mSelector) {
                case kAudioObjectPropertyBaseClass:
                    if (require_size(inDataSize, sizeof(AudioClassID)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, kAudioObjectClassID);
                    return noErr;
                case kAudioObjectPropertyClass:
                    if (require_size(inDataSize, sizeof(AudioClassID)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, kAudioStreamClassID);
                    return noErr;
                case kAudioObjectPropertyOwner:
                    if (require_size(inDataSize, sizeof(AudioObjectID)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, kObjectID_Device);
                    return noErr;
                case kAudioObjectPropertyOwnedObjects:
                    *outDataSize = 0;
                    return noErr;
                case kAudioStreamPropertyIsActive: {
                    if (require_size(inDataSize, sizeof(UInt32)) != noErr) return kAudioHardwareBadPropertySizeError;
                    UInt32 active = atomic_load_explicit(
                        inObjectID == kObjectID_Stream_Input ? &gInputStreamActive : &gOutputStreamActive,
                        memory_order_relaxed);
                    write_u32(outData, outDataSize, active ? 1 : 0);
                    return noErr;
                }
                case kAudioStreamPropertyDirection:
                    if (require_size(inDataSize, sizeof(UInt32)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, inObjectID == kObjectID_Stream_Input ? 1 : 0);
                    return noErr;
                case kAudioStreamPropertyTerminalType:
                    if (require_size(inDataSize, sizeof(UInt32)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, inObjectID == kObjectID_Stream_Input
                              ? kAudioStreamTerminalTypeMicrophone : kAudioStreamTerminalTypeSpeaker);
                    return noErr;
                case kAudioStreamPropertyStartingChannel:
                    if (require_size(inDataSize, sizeof(UInt32)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, 1);
                    return noErr;
                case kAudioStreamPropertyLatency:
                    if (require_size(inDataSize, sizeof(UInt32)) != noErr) return kAudioHardwareBadPropertySizeError;
                    write_u32(outData, outDataSize, 0);
                    return noErr;
                case kAudioStreamPropertyVirtualFormat:
                case kAudioStreamPropertyPhysicalFormat: {
                    if (require_size(inDataSize, sizeof(AudioStreamBasicDescription)) != noErr) return kAudioHardwareBadPropertySizeError;
                    AudioStreamBasicDescription format = stream_format();
                    memcpy(outData, &format, sizeof(format));
                    *outDataSize = sizeof(format);
                    return noErr;
                }
                case kAudioStreamPropertyAvailableVirtualFormats:
                case kAudioStreamPropertyAvailablePhysicalFormats: {
                    if (require_size(inDataSize, sizeof(AudioStreamRangedDescription)) != noErr) return kAudioHardwareBadPropertySizeError;
                    AudioStreamRangedDescription description;
                    memset(&description, 0, sizeof(description));
                    description.mFormat = stream_format();
                    description.mSampleRateRange.mMinimum = kSampleRate;
                    description.mSampleRateRange.mMaximum = kSampleRate;
                    memcpy(outData, &description, sizeof(description));
                    *outDataSize = sizeof(description);
                    return noErr;
                }
                default:
                    return kAudioHardwareUnknownPropertyError;
            }
        default:
            return kAudioHardwareBadObjectError;
    }
}

static OSStatus OrangeBeam_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID,
                                           pid_t inClientProcessID, const AudioObjectPropertyAddress *inAddress,
                                           UInt32 inQualifierDataSize, const void *inQualifierData,
                                           UInt32 inDataSize, const void *inData)
{
    (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (inDriver != gDriverRef || inAddress == NULL || inData == NULL) {
        return kAudioHardwareIllegalOperationError;
    }
    if (!has_property_for_object(inObjectID, inAddress)) {
        return kAudioHardwareUnknownPropertyError;
    }
    if (inObjectID == kObjectID_Box && inAddress->mSelector == kAudioBoxPropertyAcquired) {
        if (inDataSize != sizeof(UInt32)) {
            return kAudioHardwareBadPropertySizeError;
        }
        // The single device is always available; accept the host acquisition
        // handshake without changing the device list.
        if (gHost != NULL && gHost->PropertiesChanged != NULL) {
            AudioObjectPropertyAddress changed = *inAddress;
            gHost->PropertiesChanged(gHost, inObjectID, 1, &changed);
        }
        return noErr;
    }
    if ((inObjectID == kObjectID_Stream_Input || inObjectID == kObjectID_Stream_Output) &&
        inAddress->mSelector == kAudioStreamPropertyIsActive) {
        if (inDataSize != sizeof(UInt32)) {
            return kAudioHardwareBadPropertySizeError;
        }
        UInt32 active = *(const UInt32 *)inData;
        _Atomic uint32_t *target = (inObjectID == kObjectID_Stream_Input) ? &gInputStreamActive : &gOutputStreamActive;
        uint32_t previous = atomic_exchange_explicit(target, active ? 1u : 0u, memory_order_relaxed);
        if ((previous != 0) != (active != 0) && gHost != NULL && gHost->PropertiesChanged != NULL) {
            AudioObjectPropertyAddress changed = *inAddress;
            gHost->PropertiesChanged(gHost, inObjectID, 1, &changed);
        }
        return noErr;
    }
    return kAudioHardwareIllegalOperationError;
}

#pragma mark - IO

static OSStatus OrangeBeam_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID)
{
    (void)inClientID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;

    pthread_mutex_lock(&gStateMutex);
    uint32_t previous = atomic_load_explicit(&gRunningClients, memory_order_relaxed);
    if (previous == UINT32_MAX) {
        pthread_mutex_unlock(&gStateMutex);
        return kAudioHardwareIllegalOperationError;
    }
    if (previous == 0) {
        ring_reset();
        atomic_store_explicit(&gAnchorHostTime, mach_absolute_time(), memory_order_relaxed);
        atomic_fetch_add_explicit(&gClockSeed, 1, memory_order_relaxed);
    }
    atomic_store_explicit(&gRunningClients, previous + 1, memory_order_relaxed);
    pthread_mutex_unlock(&gStateMutex);
    return noErr;
}

static OSStatus OrangeBeam_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID)
{
    (void)inClientID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;

    pthread_mutex_lock(&gStateMutex);
    uint32_t previous = atomic_load_explicit(&gRunningClients, memory_order_relaxed);
    if (previous == 0) {
        pthread_mutex_unlock(&gStateMutex);
        return kAudioHardwareIllegalOperationError;
    }
    atomic_store_explicit(&gRunningClients, previous - 1, memory_order_relaxed);
    pthread_mutex_unlock(&gStateMutex);
    return noErr;
}

static OSStatus OrangeBeam_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                            UInt32 inClientID, Float64 *outSampleTime, UInt64 *outHostTime, UInt64 *outSeed)
{
    (void)inClientID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    if (outSampleTime == NULL || outHostTime == NULL || outSeed == NULL) {
        return kAudioHardwareIllegalOperationError;
    }

    UInt64 anchor = atomic_load_explicit(&gAnchorHostTime, memory_order_relaxed);
    UInt64 seed = atomic_load_explicit(&gClockSeed, memory_order_relaxed);
    UInt64 now = mach_absolute_time();
    Float64 elapsedTicks = now > anchor ? (Float64)(now - anchor) : 0.0;
    Float64 ticksPerFrame = gHostTicksPerFrame > 0.0 ? gHostTicksPerFrame : 1.0;
    Float64 elapsedFrames = elapsedTicks / ticksPerFrame;
    UInt64 periodIndex = (UInt64)(elapsedFrames / (Float64)kZeroTimeStampPeriod);
    Float64 sampleTime = (Float64)periodIndex * (Float64)kZeroTimeStampPeriod;
    UInt64 hostTime = anchor + (UInt64)(sampleTime * ticksPerFrame);

    *outSampleTime = sampleTime;
    *outHostTime = hostTime;
    *outSeed = seed;
    return noErr;
}

static OSStatus OrangeBeam_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                            UInt32 inClientID, UInt32 inOperationID,
                                            Boolean *outWillDo, Boolean *outWillDoInPlace)
{
    (void)inClientID;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    bool willDo = (inOperationID == kAudioServerPlugInIOOperationReadInput ||
                   inOperationID == kAudioServerPlugInIOOperationWriteMix);
    if (outWillDo != NULL) *outWillDo = willDo;
    if (outWillDoInPlace != NULL) *outWillDoInPlace = true;
    return noErr;
}

static OSStatus OrangeBeam_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                            UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                            const AudioServerPlugInIOCycleInfo *inIOCycleInfo)
{
    (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    return inDeviceObjectID == kObjectID_Device ? noErr : kAudioHardwareBadObjectError;
}

static OSStatus OrangeBeam_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                         AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID,
                                         UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo *inIOCycleInfo,
                                         void *ioMainBuffer, void *ioSecondaryBuffer)
{
    (void)inClientID; (void)inIOCycleInfo; (void)ioSecondaryBuffer;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    if (inDeviceObjectID != kObjectID_Device) return kAudioHardwareBadObjectError;
    if (inIOBufferFrameSize == 0) return noErr;
    if (ioMainBuffer == NULL) return kAudioHardwareIllegalOperationError;

    if (inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        if (inStreamObjectID != kObjectID_Stream_Output) return kAudioHardwareBadObjectError;
        const Float32 *source = (const Float32 *)ioMainBuffer;
        UInt64 write = atomic_load_explicit(&gWriteFrames, memory_order_relaxed);
        UInt64 read = atomic_load_explicit(&gReadFrames, memory_order_acquire);
        UInt64 newWrite = write + inIOBufferFrameSize;
        UInt64 minRead = newWrite > kRingCapacityFrames ? newWrite - kRingCapacityFrames : 0;
        if (read < minRead) {
            atomic_store_explicit(&gReadFrames, minRead, memory_order_release);
            read = minRead;
        }
        for (UInt32 i = 0; i < inIOBufferFrameSize; ++i) {
            UInt64 index = (write + i) & kRingMask;
            gRing[index * 2] = source[i * 2];
            gRing[index * 2 + 1] = source[i * 2 + 1];
        }
        atomic_store_explicit(&gWriteFrames, newWrite, memory_order_release);
        return noErr;
    }

    if (inOperationID == kAudioServerPlugInIOOperationReadInput) {
        if (inStreamObjectID != kObjectID_Stream_Input) return kAudioHardwareBadObjectError;
        Float32 *destination = (Float32 *)ioMainBuffer;
        UInt64 write = atomic_load_explicit(&gWriteFrames, memory_order_acquire);
        UInt64 read = atomic_load_explicit(&gReadFrames, memory_order_relaxed);
        if (read > write) {
            read = write;
        }
        UInt64 available = write - read;
        if (available > kRingCapacityFrames) {
            read = write - kRingCapacityFrames;
            available = kRingCapacityFrames;
        }
        UInt64 maxBuffered = (UInt64)inIOBufferFrameSize * 2;
        if (maxBuffered < kMaxBufferedFrames) maxBuffered = kMaxBufferedFrames;
        if (available > maxBuffered) {
            read = write - maxBuffered;
            available = maxBuffered;
        }
        UInt32 toCopy = (UInt32)(available < inIOBufferFrameSize ? available : inIOBufferFrameSize);
        for (UInt32 i = 0; i < toCopy; ++i) {
            UInt64 index = (read + i) & kRingMask;
            destination[i * 2] = gRing[index * 2];
            destination[i * 2 + 1] = gRing[index * 2 + 1];
        }
        if (toCopy < inIOBufferFrameSize) {
            memset(destination + (size_t)toCopy * 2, 0,
                   (size_t)(inIOBufferFrameSize - toCopy) * 2 * sizeof(Float32));
            // Underflow: resynchronize to the writer so stale samples do not
            // accumulate into a growing delay.
            read = write;
        } else {
            read += toCopy;
        }
        atomic_store_explicit(&gReadFrames, read, memory_order_release);
        return noErr;
    }

    return noErr;
}

static OSStatus OrangeBeam_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID,
                                          UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize,
                                          const AudioServerPlugInIOCycleInfo *inIOCycleInfo)
{
    (void)inClientID; (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    if (inDriver != gDriverRef) return kAudioHardwareBadObjectError;
    return inDeviceObjectID == kObjectID_Device ? noErr : kAudioHardwareBadObjectError;
}
