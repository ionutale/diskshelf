#ifndef DISK_SHELF_NETFS_H
#define DISK_SHELF_NETFS_H

#include <CoreFoundation/CoreFoundation.h>
#include <NetFS/NetFS.h>

#ifdef __cplusplus
extern "C" {
#endif

#include <stddef.h>

int ds_netfs_mount(CFURLRef url, CFURLRef mountpath, CFStringRef user, CFStringRef passwd, int isGuest, int readOnly, char *out_path, size_t out_size);

#ifdef __cplusplus
}
#endif

#endif
