// A small, typed front for the system libcurl, which Swift can't call
// directly: curl_easy_setopt takes variable arguments.
#ifndef FETCHLY_CURL_H
#define FETCHLY_CURL_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

/// Takes the bytes that arrived; nonzero stops the transfer.
typedef int (*fc_write_fn)(void *context, const char *data, size_t length);
/// Called about once a second and on every arrival; nonzero stops it.
typedef int (*fc_progress_fn)(void *context);

typedef struct {
    const char *url;
    /// NULL for the server's anonymous sign-in.
    const char *user;
    const char *password;
    /// Where the download starts in the file.
    long long offset;
    long connect_timeout;
    /// Ends the transfer when nothing arrives for this many seconds.
    long stall_seconds;
    /// Asks only for the size and date; nothing is downloaded.
    int info_only;
} fc_request;

typedef struct {
    /// Bytes still to come from `offset`; -1 when unknown.
    long long size;
    /// Seconds since 1970; -1 when unknown.
    long long modified;
    /// The server's last reply code.
    long reply;
} fc_result;

/// One connection to a server, kept between transfers so the next one
/// doesn't sign in again. Used by one thread at a time.
typedef struct fc_handle fc_handle;

fc_handle *fc_open(void);
void fc_close(fc_handle *handle);

/// Runs one FTP or FTPS transfer and returns libcurl's code, 0 when it
/// worked. Only ftp:// and ftps:// links are followed.
int fc_transfer(
    fc_handle *handle, const fc_request *request, void *context, fc_write_fn write, fc_progress_fn progress,
    fc_result *result, char *error, size_t error_length
);

#ifdef __cplusplus
}
#endif

#endif
