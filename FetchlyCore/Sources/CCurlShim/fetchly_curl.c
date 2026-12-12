#include "fetchly_curl.h"

#include <curl/curl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static pthread_once_t global_once = PTHREAD_ONCE_INIT;

static void global_init(void) {
    curl_global_init(CURL_GLOBAL_DEFAULT);
}

typedef struct {
    void *context;
    fc_write_fn write;
    fc_progress_fn progress;
} fc_calls;

static size_t on_write(char *data, size_t size, size_t count, void *user) {
    fc_calls *calls = user;
    size_t length = size * count;
    if (calls->write == NULL) return length;
    // Anything but the full length makes libcurl stop with a write error.
    return calls->write(calls->context, data, length) == 0 ? length : 0;
}

static int on_progress(void *user, curl_off_t down_total, curl_off_t down_now, curl_off_t up_total, curl_off_t up_now) {
    (void)down_total;
    (void)down_now;
    (void)up_total;
    (void)up_now;
    fc_calls *calls = user;
    return calls->progress == NULL ? 0 : calls->progress(calls->context);
}

struct fc_handle {
    CURL *curl;
};

fc_handle *fc_open(void) {
    pthread_once(&global_once, global_init);
    CURL *curl = curl_easy_init();
    if (curl == NULL) return NULL;
    fc_handle *handle = malloc(sizeof(fc_handle));
    if (handle == NULL) {
        curl_easy_cleanup(curl);
        return NULL;
    }
    handle->curl = curl;
    return handle;
}

void fc_close(fc_handle *handle) {
    if (handle == NULL) return;
    curl_easy_cleanup(handle->curl);
    free(handle);
}

int fc_transfer(
    fc_handle *handle, const fc_request *request, void *context, fc_write_fn write, fc_progress_fn progress,
    fc_result *result, char *error, size_t error_length
) {
    char buffer[CURL_ERROR_SIZE] = {0};
    result->size = -1;
    result->modified = -1;
    result->reply = 0;

    // Options go back to their defaults; the open connection stays.
    CURL *curl = handle->curl;
    curl_easy_reset(curl);
    fc_calls calls = {context, write, progress};
    curl_easy_setopt(curl, CURLOPT_URL, request->url);
    curl_easy_setopt(curl, CURLOPT_PROTOCOLS_STR, "ftp,ftps");
    curl_easy_setopt(curl, CURLOPT_REDIR_PROTOCOLS_STR, "ftp,ftps");
    curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
    curl_easy_setopt(curl, CURLOPT_ERRORBUFFER, buffer);
    curl_easy_setopt(curl, CURLOPT_CONNECTTIMEOUT, request->connect_timeout);
    curl_easy_setopt(curl, CURLOPT_TCP_KEEPALIVE, 1L);
    curl_easy_setopt(curl, CURLOPT_FILETIME, 1L);
    if (request->stall_seconds > 0) {
        curl_easy_setopt(curl, CURLOPT_LOW_SPEED_LIMIT, 1L);
        curl_easy_setopt(curl, CURLOPT_LOW_SPEED_TIME, request->stall_seconds);
    }
    if (request->user != NULL) {
        curl_easy_setopt(curl, CURLOPT_USERNAME, request->user);
        curl_easy_setopt(curl, CURLOPT_PASSWORD, request->password == NULL ? "" : request->password);
    }
    if (strncmp(request->url, "ftps:", 5) == 0) {
        curl_easy_setopt(curl, CURLOPT_USE_SSL, (long)CURLUSESSL_ALL);
        // Many FTPS servers insist that the data connection resumes the
        // control connection's TLS session; the system LibreSSL can't over
        // TLS 1.3, and the file then arrives empty.
        curl_easy_setopt(curl, CURLOPT_SSLVERSION, (long)(CURL_SSLVERSION_TLSv1_2 | CURL_SSLVERSION_MAX_TLSv1_2));
    }
    if (request->info_only) {
        curl_easy_setopt(curl, CURLOPT_NOBODY, 1L);
    } else if (request->offset > 0) {
        curl_easy_setopt(curl, CURLOPT_RESUME_FROM_LARGE, (curl_off_t)request->offset);
    }
    curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, on_write);
    curl_easy_setopt(curl, CURLOPT_WRITEDATA, &calls);
    curl_easy_setopt(curl, CURLOPT_NOPROGRESS, 0L);
    curl_easy_setopt(curl, CURLOPT_XFERINFOFUNCTION, on_progress);
    curl_easy_setopt(curl, CURLOPT_XFERINFODATA, &calls);

    CURLcode code = curl_easy_perform(curl);

    curl_off_t size = -1;
    if (curl_easy_getinfo(curl, CURLINFO_CONTENT_LENGTH_DOWNLOAD_T, &size) == CURLE_OK) result->size = size;
    curl_off_t modified = -1;
    if (curl_easy_getinfo(curl, CURLINFO_FILETIME_T, &modified) == CURLE_OK) result->modified = modified;
    long reply = 0;
    if (curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &reply) == CURLE_OK) result->reply = reply;
    if (code != CURLE_OK) {
        snprintf(error, error_length, "%s", buffer[0] != 0 ? buffer : curl_easy_strerror(code));
    }
    // The error buffer and the callbacks' context live on this stack.
    curl_easy_reset(curl);
    return (int)code;
}
