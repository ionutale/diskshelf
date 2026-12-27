#include "include/disk_shelf_curl.h"
#include <stdio.h>
#include <sys/stat.h>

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

CURLcode ds_curl_perform_quote(CURL *handle, const char *url, const char *userpwd, int useSSL, long connectTimeout, long timeout, const char *const *commands, int commandCount) {
    ds_curl_configure(handle, url, userpwd, useSSL, connectTimeout, timeout);
    struct curl_slist *list = NULL;
    for (int i = 0; i < commandCount; i++) {
        if (commands[i] == NULL) {
            continue;
        }
        struct curl_slist *next = curl_slist_append(list, commands[i]);
        if (next == NULL) {
            curl_slist_free_all(list);
            return CURLE_OUT_OF_MEMORY;
        }
        list = next;
    }
    curl_easy_setopt(handle, CURLOPT_QUOTE, list);
    curl_easy_setopt(handle, CURLOPT_NOBODY, 1L);
    CURLcode code = curl_easy_perform(handle);
    curl_easy_setopt(handle, CURLOPT_QUOTE, NULL);
    curl_easy_setopt(handle, CURLOPT_NOBODY, 0L);
    if (list != NULL) {
        curl_slist_free_all(list);
    }
    return code;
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

static CURLcode ds_curl_transfer_file(CURL *handle, const char *url, const char *userpwd, int useSSL, long connectTimeout, long timeout, const char *localPath, int upload) {
    FILE *file = fopen(localPath, upload ? "rb" : "wb");
    if (file == NULL) {
        return upload ? CURLE_READ_ERROR : CURLE_WRITE_ERROR;
    }
    ds_curl_configure(handle, url, userpwd, useSSL, connectTimeout, timeout);
    if (upload) {
        struct stat st;
        if (fstat(fileno(file), &st) != 0) {
            fclose(file);
            return CURLE_READ_ERROR;
        }
        curl_easy_setopt(handle, CURLOPT_UPLOAD, 1L);
        curl_easy_setopt(handle, CURLOPT_READDATA, file);
        curl_easy_setopt(handle, CURLOPT_INFILESIZE_LARGE, (curl_off_t)st.st_size);
    } else {
        curl_easy_setopt(handle, CURLOPT_WRITEDATA, file);
    }
    CURLcode code = curl_easy_perform(handle);
    fclose(file);
    if (code != CURLE_OK && !upload) {
        remove(localPath);
    }
    return code;
}

CURLcode ds_curl_download_file(CURL *handle, const char *url, const char *userpwd, int useSSL, long connectTimeout, long timeout, const char *localPath) {
    return ds_curl_transfer_file(handle, url, userpwd, useSSL, connectTimeout, timeout, localPath, 0);
}

CURLcode ds_curl_upload_file(CURL *handle, const char *url, const char *userpwd, int useSSL, long connectTimeout, long timeout, const char *localPath) {
    return ds_curl_transfer_file(handle, url, userpwd, useSSL, connectTimeout, timeout, localPath, 1);
}
