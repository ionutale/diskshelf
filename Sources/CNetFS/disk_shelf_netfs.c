#include "include/disk_shelf_netfs.h"

int ds_netfs_mount(CFURLRef url, CFURLRef mountpath, CFStringRef user, CFStringRef passwd, char *out_path, size_t out_size) {
    CFArrayRef mountpoints = NULL;
    int status = NetFSMountURLSync(url, mountpath, user, passwd, NULL, NULL, &mountpoints);
    if (status == 0 && mountpoints != NULL) {
        if (CFArrayGetCount(mountpoints) > 0) {
            CFStringRef first = (CFStringRef)CFArrayGetValueAtIndex(mountpoints, 0);
            if (first != NULL && CFGetTypeID(first) == CFStringGetTypeID()) {
                CFStringGetFileSystemRepresentation(first, out_path, (CFIndex)out_size);
            }
        }
        CFRelease(mountpoints);
    }
    return status;
}
