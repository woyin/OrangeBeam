#include <CoreFoundation/CoreFoundation.h>
#include <CoreAudio/AudioServerPlugIn.h>
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
    if (argc != 2) { fprintf(stderr, "usage: %s BUNDLE\n", argv[0]); return 2; }
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)argv[1], strlen(argv[1]), true);
    CFPlugInRef plugin = CFPlugInCreate(NULL, url);
    if (!plugin) { fprintf(stderr, "FAIL: CFPlugInCreate\n"); return 1; }
    CFArrayRef factories = CFPlugInFindFactoriesForPlugInTypeInPlugIn(kAudioServerPlugInTypeUUID, plugin);
    if (!factories || CFArrayGetCount(factories) < 1) { fprintf(stderr, "FAIL: no factory\n"); return 1; }
    CFUUIDRef factoryUUID = (CFUUIDRef)CFArrayGetValueAtIndex(factories, 0);
    void *driver = CFPlugInInstanceCreate(NULL, factoryUUID, kAudioServerPlugInTypeUUID);
    if (!driver) { fprintf(stderr, "FAIL: instance create\n"); return 1; }
        AudioServerPlugInDriverInterface **iface = (AudioServerPlugInDriverInterface **)driver;
    if (!iface || !*iface) { fprintf(stderr, "FAIL: interface\n"); return 1; }
    void *queried = NULL;
    CFUUIDBytes bytes = CFUUIDGetUUIDBytes(kAudioServerPlugInDriverInterfaceUUID);
    HRESULT hr = (*iface)->QueryInterface(driver, bytes, &queried);
    if (hr != S_OK || !queried) { fprintf(stderr, "FAIL: QueryInterface hr=%d\n", (int)hr); return 1; }
    printf("PASS CFPlugIn factory and QueryInterface\n");
    return 0;
}
