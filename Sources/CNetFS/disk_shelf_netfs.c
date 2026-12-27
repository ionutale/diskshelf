#include "include/disk_shelf_netfs.h"
#include <errno.h>
#include <string.h>
#include <sys/mount.h>

int ds_netfs_mount(CFURLRef url, CFURLRef mountpath, CFStringRef user, CFStringRef passwd, int isGuest, int readOnly, char *out_path, size_t out_size) {
    if (out_path == NULL || out_size == 0) {
        return EINVAL;
    }
    out_path[0] = '\0';

    CFMutableDictionaryRef openOptions = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
    );
    CFMutableDictionaryRef mountOptions = CFDictionaryCreateMutable(
        kCFAllocatorDefault, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks
    );
    if (openOptions == NULL || mountOptions == NULL) {
        if (openOptions) CFRelease(openOptions);
        if (mountOptions) CFRelease(mountOptions);
        return ENOMEM;
    }

    CFDictionarySetValue(openOptions, kNAUIOptionKey, kNAUIOptionNoUI);
    CFDictionarySetValue(openOptions, kNetFSForceNewSessionKey, kCFBooleanTrue);
    if (isGuest) {
        CFDictionarySetValue(openOptions, kNetFSUseGuestKey, kCFBooleanTrue);
    }
    CFDictionarySetValue(mountOptions, kNetFSMountAtMountDirKey, kCFBooleanTrue);
    int flags = MNT_DONTBROWSE | (readOnly ? MNT_RDONLY : 0);
    CFNumberRef flagsNumber = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &flags);
    if (flagsNumber == NULL) {
        CFRelease(openOptions);
        CFRelease(mountOptions);
        return ENOMEM;
    }
    CFDictionarySetValue(mountOptions, kNetFSMountFlagsKey, flagsNumber);
    CFRelease(flagsNumber);

    CFArrayRef mountpoints = NULL;
    int status = NetFSMountURLSync(url, mountpath, user, passwd, openOptions, mountOptions, &mountpoints);
    CFRelease(openOptions);
    CFRelease(mountOptions);

    if (status != 0) {
        if (mountpoints != NULL) CFRelease(mountpoints);
        return status;
    }
    int result = 0;
    CFStringRef first = NULL;
    if (mountpoints != NULL && CFArrayGetCount(mountpoints) > 0) {
        CFTypeRef value = CFArrayGetValueAtIndex(mountpoints, 0);
        if (value != NULL && CFGetTypeID(value) == CFStringGetTypeID()) {
            first = (CFStringRef)value;
        }
    }
    if (first != NULL && CFStringGetFileSystemRepresentation(first, out_path, (CFIndex)out_size) && out_path[0] != '\0') {
        result = 0;
    } else if (mountpath != NULL && CFURLGetFileSystemRepresentation(mountpath, true, (UInt8 *)out_path, (CFIndex)out_size) && out_path[0] != '\0') {
        // NetFS mounted successfully; fall back to the requested mount directory when it returns no path.
        result = 0;
    } else {
        result = EIO;
    }
    if (mountpoints != NULL) CFRelease(mountpoints);
    return result;
}
