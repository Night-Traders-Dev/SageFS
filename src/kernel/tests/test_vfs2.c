#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/falloc.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/sendfile.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <sys/xattr.h>
#include <unistd.h>

#define ACL_ACCESS "system.posix_acl_access"
#define ACL_USER_OBJ 0x01
#define ACL_USER 0x02
#define ACL_GROUP_OBJ 0x04
#define ACL_MASK 0x10
#define ACL_OTHER 0x20
#define ACL_UNDEFINED_ID 0xffffffffu

static int failures;

static void check(int cond, const char *what)
{
	if (!cond) {
		printf("FAIL: %s (errno=%d %s)\n", what, errno, strerror(errno));
		failures++;
	} else {
		printf("PASS: %s\n", what);
	}
}

static void write_file(const char *path, const char *data)
{
	int fd = open(path, O_CREAT | O_RDWR | O_TRUNC, 0600);

	check(fd >= 0, "create file");
	if (fd >= 0) {
		check(write(fd, data, strlen(data)) == (ssize_t)strlen(data),
		      "write file");
		close(fd);
	}
}

static void check_file(const char *path, const char *data)
{
	char buf[128] = {0};
	int fd = open(path, O_RDONLY);
	ssize_t n;

	check(fd >= 0, "open file");
	if (fd < 0)
		return;
	n = read(fd, buf, sizeof(buf) - 1);
	close(fd);
	check(n == (ssize_t)strlen(data) && memcmp(buf, data, strlen(data)) == 0,
	      "file contents");
}

static int bytes_are(const unsigned char *buf, size_t len, unsigned char value)
{
	size_t i;

	for (i = 0; i < len; i++)
		if (buf[i] != value)
			return 0;

	return 1;
}

static int set_acl(const char *path)
{
	uint16_t tags[] = { ACL_USER_OBJ, ACL_USER, ACL_GROUP_OBJ, ACL_MASK, ACL_OTHER };
	uint16_t perms[] = { 6, 4, 4, 4, 0 };
	uint32_t ids[] = { ACL_UNDEFINED_ID, 1000, ACL_UNDEFINED_ID,
			   ACL_UNDEFINED_ID, ACL_UNDEFINED_ID };
	unsigned char buf[4 + 8 * 5];
	uint32_t version = 2;
	int i;

	memcpy(buf, &version, sizeof(version));
	for (i = 0; i < 5; i++) {
		memcpy(buf + 4 + i * 8, &tags[i], sizeof(uint16_t));
		memcpy(buf + 6 + i * 8, &perms[i], sizeof(uint16_t));
		memcpy(buf + 8 + i * 8, &ids[i], sizeof(uint32_t));
	}
	return setxattr(path, ACL_ACCESS, buf, sizeof(buf), 0);
}

int main(void)
{
	char buf[128];
	char *m;
	int src, dst, fd, p[2];
	ssize_t n;
	off_t off;

	write_file("/mnt/copy-src", "0123456789");
	write_file("/mnt/copy-dst", "");
	src = open("/mnt/copy-src", O_RDONLY);
	dst = open("/mnt/copy-dst", O_RDWR);
	check(src >= 0 && dst >= 0, "open copy files");
	if (src >= 0 && dst >= 0) {
		off = 2;
		n = copy_file_range(src, &off, dst, NULL, 4, 0);
		check(n == 4 && off == 6, "copy_file_range offset");
		close(src);
		close(dst);
		check_file("/mnt/copy-dst", "2345");

		src = open("/mnt/copy-src", O_RDONLY);
		dst = open("/mnt/copy-dst", O_WRONLY | O_TRUNC);
		off = 100;
		n = copy_file_range(src, &off, dst, NULL, 4, 0);
		check(n == 0, "copy_file_range beyond EOF");
		close(src);
		close(dst);

		src = open("/mnt/copy-src", O_RDONLY);
		dst = open("/mnt/copy-dst", O_WRONLY | O_TRUNC);
		n = copy_file_range(src, NULL, dst, NULL, 0, 0);
		check(n == 0, "copy_file_range zero length");
		close(src);
		close(dst);
	}

	write_file("/mnt/splice-src", "0123456789");
	write_file("/mnt/splice-dst", "");
	src = open("/mnt/splice-src", O_RDONLY);
	dst = open("/mnt/splice-dst", O_WRONLY);
	check(src >= 0 && dst >= 0, "open splice files");
	if (src >= 0 && dst >= 0) {
		check(pipe(p) == 0, "pipe");
		off = 1;
		n = splice(src, &off, p[1], NULL, 3, 0);
		check(n == 3 && off == 4, "splice offset read");
		n = splice(p[0], NULL, dst, NULL, 3, 0);
		check(n == 3, "splice offset write");
		close(p[0]);
		close(p[1]);
		close(src);
		close(dst);
		check_file("/mnt/splice-dst", "123");
	}

	write_file("/mnt/send-src", "0123456789");
	write_file("/mnt/send-dst", "");
	src = open("/mnt/send-src", O_RDONLY);
	dst = open("/mnt/send-dst", O_WRONLY);
	check(src >= 0 && dst >= 0, "open sendfile files");
	if (src >= 0 && dst >= 0) {
		off = 2;
		n = sendfile(dst, src, &off, 3);
		check(n == 3 && off == 5, "sendfile offset");
		close(src);
		close(dst);
		check_file("/mnt/send-dst", "234");
	}

	write_file("/mnt/open-unlink", "open-unlink");
	fd = open("/mnt/open-unlink", O_RDWR);
	check(fd >= 0, "open unlink file");
	if (fd >= 0) {
		check(unlink("/mnt/open-unlink") == 0, "unlink open file");
		check(pread(fd, buf, 11, 0) == 11 &&
		      memcmp(buf, "open-unlink", 11) == 0,
		      "read unlinked open file");
		check(pwrite(fd, "X", 1, 0) == 1, "write unlinked open file");
		check(ftruncate(fd, 1) == 0, "truncate unlinked open file");
		check(pread(fd, buf, sizeof(buf), 0) == 1 && buf[0] == 'X',
		      "data after truncate unlinked file");
		close(fd);
	}

	write_file("/mnt/ren-open", "rename-open");
	fd = open("/mnt/ren-open", O_RDWR);
	check(fd >= 0, "open rename file");
	if (fd >= 0) {
		check(rename("/mnt/ren-open", "/mnt/ren-open2") == 0,
		      "rename open file");
		check(pread(fd, buf, 11, 0) == 11 &&
		      memcmp(buf, "rename-open", 11) == 0,
		      "read renamed open file");
		check(pwrite(fd, "Y", 1, 0) == 1, "write renamed open file");
		close(fd);
		check_file("/mnt/ren-open2", "Yename-open");
		unlink("/mnt/ren-open2");
	}

	write_file("/mnt/map-private", "ABC");
	fd = open("/mnt/map-private", O_RDWR);
	check(fd >= 0, "open private map");
	if (fd >= 0) {
		m = mmap(NULL, 3, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
		check(m != MAP_FAILED, "mmap private");
		if (m != MAP_FAILED) {
			m[0] = 'Z';
			check(msync(m, 3, MS_SYNC) == 0, "msync private");
			munmap(m, 3);
			check_file("/mnt/map-private", "ABC");
		}
		m = mmap(NULL, 3, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
		check(m != MAP_FAILED, "mmap shared");
		if (m != MAP_FAILED) {
			m[1] = 'Z';
			check(msync(m, 3, MS_SYNC) == 0, "msync shared");
			munmap(m, 3);
			check_file("/mnt/map-private", "AZC");
		}
		close(fd);
	}
	unlink("/mnt/map-private");

	write_file("/mnt/sync", "sync");
	fd = open("/mnt/sync", O_RDWR);
	check(fd >= 0, "open sync file");
	if (fd >= 0) {
		check(fsync(fd) == 0, "fsync");
		check(fdatasync(fd) == 0, "fdatasync");
		check(posix_fadvise(fd, 0, 0, POSIX_FADV_DONTNEED) == 0,
		      "posix_fadvise");
		check(syncfs(fd) == 0, "syncfs");
		close(fd);
	}
	unlink("/mnt/sync");

	write_file("/mnt/ex1", "one");
	write_file("/mnt/ex2", "two");
	check(syscall(SYS_renameat2, AT_FDCWD, "/mnt/ex1", AT_FDCWD, "/mnt/ex2",
		      RENAME_EXCHANGE) == 0, "RENAME_EXCHANGE");
	check_file("/mnt/ex1", "two");
	check_file("/mnt/ex2", "one");
	unlink("/mnt/ex1");
	unlink("/mnt/ex2");

	write_file("/mnt/meta", "metadata");
	check(setxattr("/mnt/meta", "user.rename", "value", 5, 0) == 0,
	      "setxattr before rename");
	check(set_acl("/mnt/meta") == 0, "set ACL before rename");
	check(rename("/mnt/meta", "/mnt/meta2") == 0, "rename metadata file");
	n = getxattr("/mnt/meta2", "user.rename", buf, sizeof(buf));
	check(n == 5 && memcmp(buf, "value", 5) == 0,
	      "xattr survives rename");
	n = getxattr("/mnt/meta2", ACL_ACCESS, buf, sizeof(buf));
	check(n > 0, "ACL survives rename");
	unlink("/mnt/meta2");

	write_file("/mnt/falloc-zero", "abc");
	fd = open("/mnt/falloc-zero", O_RDWR);
	check(fd >= 0, "open fallocate zero test");
	if (fd >= 0) {
		errno = 0;
		check(fallocate(fd, 0, 0, 0) == -1 && errno == EINVAL,
		      "reject zero-length fallocate");
		errno = 0;
		check(fallocate(fd, FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE,
				0, 0) == -1 && errno == EINVAL,
		      "reject zero-length punch hole");
		close(fd);
	}
	unlink("/mnt/falloc-zero");

	fd = open("/mnt/falloc-range", O_CREAT | O_RDWR | O_TRUNC, 0600);
	check(fd >= 0, "open unaligned fallocate file");
	if (fd >= 0) {
		unsigned char data[12288];
		unsigned char rbuf[12288];
		struct stat st;

		memset(data, 'A', sizeof(data));
		check(write(fd, data, sizeof(data)) == sizeof(data),
		      "write unaligned fallocate data");
		check(fallocate(fd, FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE,
				100, 200) == 0,
		      "punch unaligned hole");
		check(pread(fd, rbuf, 100, 0) == 100 &&
		      bytes_are(rbuf, 100, 'A'),
		      "punch preserves data before range");
		check(pread(fd, rbuf, 200, 100) == 200 &&
		      bytes_are(rbuf, 200, 0),
		      "punch zeroes unaligned range");
		check(pread(fd, rbuf, 300, 300) == 300 &&
		      bytes_are(rbuf, 300, 'A'),
		      "punch preserves data after range");
		check(fstat(fd, &st) == 0 && st.st_size == sizeof(data),
		      "punch preserves file size");
		check(fallocate(fd, FALLOC_FL_ZERO_RANGE | FALLOC_FL_KEEP_SIZE,
				1000, 500) == 0,
		      "zero unaligned range");
		check(pread(fd, rbuf, 500, 1000) == 500 &&
		      bytes_are(rbuf, 500, 0),
		      "zero range clears unaligned data");
		check(pread(fd, rbuf, 100, 900) == 100 &&
		      bytes_are(rbuf, 100, 'A'),
		      "zero range preserves preceding data");
		check(pread(fd, rbuf, 100, 1500) == 100 &&
		      bytes_are(rbuf, 100, 'A'),
		      "zero range preserves following data");
		check(fallocate(fd, FALLOC_FL_ZERO_RANGE,
				sizeof(data), 4096) == 0,
		      "zero range extends file");
		check(fstat(fd, &st) == 0 &&
		      st.st_size == (off_t)sizeof(data) + 4096,
		      "zero range updates file size");
		check(pread(fd, rbuf, 4096, sizeof(data)) == 4096 &&
		      bytes_are(rbuf, 4096, 0),
		      "zero range initializes extended range");
		close(fd);
	}
	unlink("/mnt/falloc-range");

	fd = open("/mnt", O_TMPFILE | O_RDWR, 0600);
	check(fd >= 0, "open O_TMPFILE");
	if (fd >= 0) {
		check(write(fd, "tmpfile", 7) == 7, "write O_TMPFILE");
		check(linkat(fd, "", AT_FDCWD, "/mnt/tmpfile-linked",
			     AT_EMPTY_PATH) == 0, "link O_TMPFILE");
		close(fd);
		check_file("/mnt/tmpfile-linked", "tmpfile");
		unlink("/mnt/tmpfile-linked");
	}

	unlink("/mnt/copy-src");
	unlink("/mnt/copy-dst");
	unlink("/mnt/splice-src");
	unlink("/mnt/splice-dst");
	unlink("/mnt/send-src");
	unlink("/mnt/send-dst");
	printf("=== VFS2 RESULT: %s (%d failures) ===\n",
	       failures ? "FAIL" : "PASS", failures);
	return failures ? 1 : 0;
}
