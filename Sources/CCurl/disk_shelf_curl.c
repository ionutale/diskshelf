#include "include/disk_shelf_curl.h"
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>

CURLcode ds_curl_set_url(CURL *handle, const char *url) {
    return curl_easy_setopt(handle, CURLOPT_URL, url);
}

CURLcode ds_curl_set_userpwd(CURL *handle, const char *userpwd) {
    return curl_easy_setopt(handle, CURLOPT_USERPWD, userpwd);
}

CURLcode ds_curl_set_string(CURL *handle, CURLoption option, const char *value) {
    return curl_easy_setopt(handle, option, value);
}

CURLcode ds_curl_set_long(CURL *handle, CURLoption option, long value) {
    return curl_easy_setopt(handle, option, value);
}

CURLcode ds_curl_set_write_callback(CURL *handle, ds_curl_write_cb callback, void *userdata) {
    CURLcode code = curl_easy_setopt(handle, CURLOPT_WRITEFUNCTION, callback);
    if (code == CURLE_OK) {
        code = curl_easy_setopt(handle, CURLOPT_WRITEDATA, userdata);
    }
    return code;
}

CURLcode ds_curl_set_xferinfo_callback(CURL *handle, ds_curl_xferinfo_cb callback, void *userdata) {
    CURLcode code = curl_easy_setopt(handle, CURLOPT_XFERINFOFUNCTION, callback);
    if (code == CURLE_OK) {
        code = curl_easy_setopt(handle, CURLOPT_XFERINFODATA, userdata);
    }
    if (code == CURLE_OK) {
        code = curl_easy_setopt(handle, CURLOPT_NOPROGRESS, 0L);
    }
    return code;
}

CURLcode ds_curl_configure(CURL *handle, const char *url, const char *userpwd, int useSSL, long connectTimeout, long timeout) {
    CURLcode code = curl_easy_setopt(handle, CURLOPT_URL, url);
    if (code != CURLE_OK) return code;
    if (userpwd != NULL) {
        code = curl_easy_setopt(handle, CURLOPT_USERPWD, userpwd);
        if (code != CURLE_OK) return code;
    }
    code = curl_easy_setopt(handle, CURLOPT_USE_SSL, useSSL ? CURLUSESSL_ALL : CURLUSESSL_NONE);
    if (code != CURLE_OK) return code;
    code = curl_easy_setopt(handle, CURLOPT_CONNECTTIMEOUT, connectTimeout);
    if (code != CURLE_OK) return code;
    code = curl_easy_setopt(handle, CURLOPT_SERVER_RESPONSE_TIMEOUT, 30L);
    if (code != CURLE_OK) return code;
    code = curl_easy_setopt(handle, CURLOPT_TIMEOUT, timeout);
    if (code != CURLE_OK) return code;
    code = curl_easy_setopt(handle, CURLOPT_LOW_SPEED_LIMIT, 1L);
    if (code != CURLE_OK) return code;
    code = curl_easy_setopt(handle, CURLOPT_LOW_SPEED_TIME, 60L);
    if (code != CURLE_OK) return code;
    code = curl_easy_setopt(handle, CURLOPT_NOSIGNAL, 1L);
    if (code != CURLE_OK) return code;
    code = curl_easy_setopt(handle, CURLOPT_FTP_USE_EPSV, 1L);
    if (code != CURLE_OK) return code;
    code = curl_easy_setopt(handle, CURLOPT_FOLLOWLOCATION, 0L);
    if (code != CURLE_OK) return code;
    code = curl_easy_setopt(handle, CURLOPT_DIRLISTONLY, 0L);
    if (code != CURLE_OK) return code;
    code = curl_easy_setopt(handle, CURLOPT_FTP_SKIP_PASV_IP, 1L);
    if (code != CURLE_OK) return code;
    return CURLE_OK;
}

CURLcode ds_curl_set_custom_request(CURL *handle, const char *request) {
    return curl_easy_setopt(handle, CURLOPT_CUSTOMREQUEST, request);
}

CURLcode ds_curl_perform(CURL *handle) {
    return curl_easy_perform(handle);
}

CURLcode ds_curl_perform_quote(CURL *handle, const char *url, const char *userpwd, int useSSL, long connectTimeout, long timeout, const char *const *commands, int commandCount) {
    CURLcode code = ds_curl_configure(handle, url, userpwd, useSSL, connectTimeout, timeout);
    if (code != CURLE_OK) return code;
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
    code = curl_easy_setopt(handle, CURLOPT_QUOTE, list);
    if (code == CURLE_OK) {
        code = curl_easy_setopt(handle, CURLOPT_NOBODY, 1L);
    }
    if (code == CURLE_OK) {
        code = curl_easy_perform(handle);
    }
    if (list != NULL) {
        curl_slist_free_all(list);
    }
    return code;
}

static CURLcode ds_curl_transfer_file(CURL *handle, const char *url, const char *userpwd, int useSSL, long connectTimeout, long timeout, const char *localPath, int upload) {
    FILE *file = NULL;
    int downloadCreated = 0;
    if (upload) {
        file = fopen(localPath, "rb");
        if (file == NULL) {
            return CURLE_READ_ERROR;
        }
    } else {
        int fd = open(localPath, O_WRONLY | O_CREAT | O_EXCL, 0600);
        if (fd < 0) {
            return CURLE_WRITE_ERROR;
        }
        file = fdopen(fd, "wb");
        if (file == NULL) {
            close(fd);
            unlink(localPath);
            return CURLE_WRITE_ERROR;
        }
        downloadCreated = 1;
    }
    CURLcode code = ds_curl_configure(handle, url, userpwd, useSSL, connectTimeout, timeout);
    if (code == CURLE_OK && upload) {
        struct stat st;
        if (fstat(fileno(file), &st) != 0) {
            code = CURLE_READ_ERROR;
        } else {
            code = curl_easy_setopt(handle, CURLOPT_UPLOAD, 1L);
            if (code == CURLE_OK) code = curl_easy_setopt(handle, CURLOPT_READDATA, file);
            if (code == CURLE_OK) code = curl_easy_setopt(handle, CURLOPT_INFILESIZE_LARGE, (curl_off_t)st.st_size);
        }
    } else if (code == CURLE_OK) {
        code = curl_easy_setopt(handle, CURLOPT_WRITEDATA, file);
    }
    if (code == CURLE_OK) {
        code = curl_easy_perform(handle);
    }
    fclose(file);
    if (code != CURLE_OK && downloadCreated) {
        unlink(localPath);
    }
    return code;
}

CURLcode ds_curl_download_file(CURL *handle, const char *url, const char *userpwd, int useSSL, long connectTimeout, long timeout, const char *localPath) {
    return ds_curl_transfer_file(handle, url, userpwd, useSSL, connectTimeout, timeout, localPath, 0);
}

CURLcode ds_curl_upload_file(CURL *handle, const char *url, const char *userpwd, int useSSL, long connectTimeout, long timeout, const char *localPath) {
    return ds_curl_transfer_file(handle, url, userpwd, useSSL, connectTimeout, timeout, localPath, 1);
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
