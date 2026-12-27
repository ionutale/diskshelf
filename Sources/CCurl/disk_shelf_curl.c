#include "include/disk_shelf_curl.h"

void ds_curl_set_url(CURL *handle, const char *url) {
    curl_easy_setopt(handle, CURLOPT_URL, url);
}

void ds_curl_set_userpwd(CURL *handle, const char *userpwd) {
    curl_easy_setopt(handle, CURLOPT_USERPWD, userpwd);
}

void ds_curl_set_string(CURL *handle, CURLoption option, const char *value) {
    curl_easy_setopt(handle, option, value);
}

void ds_curl_set_long(CURL *handle, CURLoption option, long value) {
    curl_easy_setopt(handle, option, value);
}

void ds_curl_set_write_callback(CURL *handle, ds_curl_write_cb callback, void *userdata) {
    curl_easy_setopt(handle, CURLOPT_WRITEFUNCTION, callback);
    curl_easy_setopt(handle, CURLOPT_WRITEDATA, userdata);
}

void ds_curl_set_xferinfo_callback(CURL *handle, ds_curl_xferinfo_cb callback, void *userdata) {
    curl_easy_setopt(handle, CURLOPT_XFERINFOFUNCTION, callback);
    curl_easy_setopt(handle, CURLOPT_XFERINFODATA, userdata);
    curl_easy_setopt(handle, CURLOPT_NOPROGRESS, 0L);
}

void ds_curl_configure(CURL *handle, const char *url, const char *userpwd, int useSSL, long connectTimeout, long timeout) {
    curl_easy_setopt(handle, CURLOPT_URL, url);
    if (userpwd != NULL) {
        curl_easy_setopt(handle, CURLOPT_USERPWD, userpwd);
    }
    curl_easy_setopt(handle, CURLOPT_USE_SSL, useSSL ? CURLUSESSL_ALL : CURLUSESSL_NONE);
    curl_easy_setopt(handle, CURLOPT_CONNECTTIMEOUT, connectTimeout);
    curl_easy_setopt(handle, CURLOPT_TIMEOUT, timeout);
    curl_easy_setopt(handle, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(handle, CURLOPT_FTP_USE_EPSV, 1L);
    curl_easy_setopt(handle, CURLOPT_FOLLOWLOCATION, 0L);
    curl_easy_setopt(handle, CURLOPT_DIRLISTONLY, 0L);
    curl_easy_setopt(handle, CURLOPT_FTP_SKIP_PASV_IP, 0L);
}

CURLcode ds_curl_perform(CURL *handle) {
    return curl_easy_perform(handle);
}

const char *ds_curl_strerror(CURLcode code) {
    return curl_easy_strerror(code);
}

CURL *ds_curl_easy_init(void) {
    return curl_easy_init();
}

void ds_curl_easy_cleanup(CURL *handle) {
    curl_easy_cleanup(handle);
}
