#ifndef FASTREAD_CLIBARCHIVE_H
#define FASTREAD_CLIBARCHIVE_H

/*
 * macOS ships /usr/lib/libarchive.2.dylib in the OS runtime, but standard Xcode /
 * CommandLineTools SDKs do not include <archive.h> or <archive_entry.h>.
 * These declarations mirror the stable libarchive.2 C ABI used by FastRead.
 * Keep signatures synchronized when bumping minimum macOS or auditing SDK updates.
 */

#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

struct archive;
struct archive_entry;

#define FR_ARCHIVE_EOF 1
#define FR_ARCHIVE_OK 0
#define FR_ARCHIVE_RETRY (-10)
#define FR_ARCHIVE_WARN (-20)
#define FR_ARCHIVE_FAILED (-25)
#define FR_ARCHIVE_FATAL (-30)

#define FR_AE_IFMT   ((mode_t)0170000)
#define FR_AE_IFREG  ((mode_t)0100000)
#define FR_AE_IFLNK  ((mode_t)0120000)
#define FR_AE_IFDIR  ((mode_t)0040000)

struct archive *archive_read_new(void);
int archive_read_support_filter_all(struct archive *);
int archive_read_support_format_rar(struct archive *);
int archive_read_support_format_rar5(struct archive *);
int archive_read_support_format_7zip(struct archive *);
int archive_read_open_filename(struct archive *, const char *filename, size_t block_size);
int archive_read_next_header(struct archive *, struct archive_entry **);
ssize_t archive_read_data(struct archive *, void *buff, size_t len);
int archive_read_data_skip(struct archive *);
int archive_read_has_encrypted_entries(struct archive *);
int archive_read_close(struct archive *);
int archive_read_free(struct archive *);
const char *archive_error_string(struct archive *);

const char *archive_entry_pathname_utf8(struct archive_entry *);
const char *archive_entry_pathname(struct archive_entry *);
mode_t archive_entry_filetype(struct archive_entry *);
int64_t archive_entry_size(struct archive_entry *);
int archive_entry_size_is_set(struct archive_entry *);
int archive_entry_is_encrypted(struct archive_entry *);
const char *archive_entry_symlink(struct archive_entry *);

struct archive *archive_write_new(void);
int archive_write_set_format_7zip(struct archive *);
int archive_write_open_filename(struct archive *, const char *filename);
int archive_write_header(struct archive *, struct archive_entry *);
ssize_t archive_write_data(struct archive *, const void *data, size_t size);
int archive_write_close(struct archive *);
int archive_write_free(struct archive *);

struct archive_entry *archive_entry_new(void);
void archive_entry_free(struct archive_entry *);
void archive_entry_set_pathname(struct archive_entry *, const char *);
void archive_entry_set_size(struct archive_entry *, int64_t);
void archive_entry_set_filetype(struct archive_entry *, unsigned int);
void archive_entry_set_perm(struct archive_entry *, mode_t);
void archive_entry_set_symlink(struct archive_entry *, const char *);

#ifdef __cplusplus
}
#endif

#endif /* FASTREAD_CLIBARCHIVE_H */
