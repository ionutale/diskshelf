#ifndef DISK_SHELF_CURL_H
#define DISK_SHELF_CURL_H

#include <curl/curl.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef size_t (*ds_curl_write_cb)(char *ptr, size_t size, size_t nmemb, void *userdata);
typedef int (*ds_curl_xferinfo_cb)(void *clientp, curl_off_t dltotal, curl_off_t dlnow, curl_off_t ultotal, curl_off_t ulnow);

CURLcode ds_curl_set_url(CURL *handle, const char *url);
CURLcode ds_curl_set_userpwd(CURL *handle, const char *userpwd);
CURLcode ds_curl_set_string(CURL *handle, CURLoption option, const char *value);
CURLcode ds_curl_set_long(CURL *handle, CURLoption option, long value);
CURLcode ds_curl_set_write_callback(CURL *handle, ds_curl_write_cb callback, void *userdata);
CURLcode ds_curl_set_xferinfo_callback(CURL *handle, ds_curl_xferinfo_cb callback, void *userdata);
CURLcode ds_curl_configure(CURL *handle, const char *url, const char *userpwd, int useSSL, long connectTimeout, long timeout);
CURLcode ds_curl_set_custom_request(CURL *handle, const char *request);
CURLcode ds_curl_perform(CURL *handle);
CURLcode ds_curl_perform_quote(CURL *handle, const char *url, const char *userpwd, int useSSL, long connectTimeout, long timeout, const char *const *commands, int commandCount);
CURLcode ds_curl_download_file(CURL *handle, const char *url, const char *userpwd, int useSSL, long connectTimeout, long timeout, const char *localPath);
CURLcode ds_curl_upload_file(CURL *handle, const char *url, const char *userpwd, int useSSL, long connectTimeout, long timeout, const char *localPath);
const char *ds_curl_strerror(CURLcode code);
CURL *ds_curl_easy_init(void);
void ds_curl_easy_cleanup(CURL *handle);

#ifdef __cplusplus
}
#endif

#endif
