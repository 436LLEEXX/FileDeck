#pragma once
#include <stdint.h>
#include <stddef.h>
#include <sys/types.h>

// Public libarchive 3.x C ABI used by FileDeckArchive.xcframework.
struct archive;
struct archive_entry;

struct archive *fd_archive_read_new(void);
int fd_archive_read_support_filter_all(struct archive *);
int fd_archive_read_support_format_all(struct archive *);
int fd_archive_read_support_format_raw(struct archive *);
int fd_archive_read_add_passphrase(struct archive *, const char *);
int fd_archive_read_open_filename(struct archive *, const char *, size_t);
int fd_archive_read_next_header(struct archive *, struct archive_entry **);
int fd_archive_format(struct archive *);
ssize_t fd_archive_read_data(struct archive *, void *, size_t);
int fd_archive_read_free(struct archive *);

struct archive *fd_archive_write_new(void);
int fd_archive_write_set_format_zip(struct archive *);
int fd_archive_write_set_format_7zip(struct archive *);
int fd_archive_write_set_format_pax_restricted(struct archive *);
int fd_archive_write_add_filter_gzip(struct archive *);
int fd_archive_write_open_filename(struct archive *, const char *);
int fd_archive_write_header(struct archive *, struct archive_entry *);
ssize_t fd_archive_write_data(struct archive *, const void *, size_t);
int fd_archive_write_finish_entry(struct archive *);
int fd_archive_write_close(struct archive *);
int fd_archive_write_free(struct archive *);
const char *fd_archive_error_string(struct archive *);

struct archive_entry *fd_archive_entry_new(void);
void fd_archive_entry_free(struct archive_entry *);
const char *fd_archive_entry_pathname(struct archive_entry *);
const char *fd_archive_entry_pathname_utf8(struct archive_entry *);
const char *fd_archive_entry_hardlink(struct archive_entry *);
mode_t fd_archive_entry_filetype(struct archive_entry *);
void fd_archive_entry_set_pathname_utf8(struct archive_entry *, const char *);
void fd_archive_entry_set_filetype(struct archive_entry *, unsigned int);
void fd_archive_entry_set_perm(struct archive_entry *, mode_t);
void fd_archive_entry_set_size(struct archive_entry *, int64_t);
