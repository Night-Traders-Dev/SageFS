#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/sendfile.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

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
	char buf[64] = {0};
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

int main(void)
{
	char buf[8192];
	int src, dst, p[2];
	ssize_t n;
	struct stat st;
	struct statfs sfs;
	off_t off;

	write_file("/mnt/src", "splice-data");
	src = open("/mnt/src", O_RDONLY);
	dst = open("/mnt/dst", O_CREAT | O_RDWR | O_TRUNC, 0600);
	check(src >= 0 && dst >= 0, "open splice files");
	if (src >= 0 && dst >= 0) {
		check(pipe(p) == 0, "pipe");
		n = splice(src, NULL, p[1], NULL, 11, 0);
		check(n == 11, "splice file to pipe");
		n = splice(p[0], NULL, dst, NULL, 11, 0);
		check(n == 11, "splice pipe to file");
		close(p[0]);
		close(p[1]);
		close(src);
		close(dst);
		check_file("/mnt/dst", "splice-data");
	}

	write_file("/mnt/src", "sendfile-data");
	write_file("/mnt/dst", "");
	src = open("/mnt/src", O_RDONLY);
	dst = open("/mnt/dst", O_WRONLY | O_TRUNC);
	check(src >= 0 && dst >= 0, "open sendfile files");
	if (src >= 0 && dst >= 0) {
		off = 0;
		n = sendfile(dst, src, &off, 13);
		check(n == 13 && off == 13, "sendfile");
		close(src);
		close(dst);
		check_file("/mnt/dst", "sendfile-data");
	}

	write_file("/mnt/src", "copy-range-data");
	write_file("/mnt/dst", "");
	src = open("/mnt/src", O_RDONLY);
	dst = open("/mnt/dst", O_WRONLY | O_TRUNC);
	check(src >= 0 && dst >= 0, "open copy files");
	if (src >= 0 && dst >= 0) {
		off = 0;
		n = copy_file_range(src, NULL, dst, NULL, 15, 0);
		check(n == 15, "copy_file_range");
		close(src);
		close(dst);
		check_file("/mnt/dst", "copy-range-data");
	}

	write_file("/mnt/mmap", "mmap-data");
	{
		struct timespec oldts[2] = { { 0, 0 }, { 0, 0 } };

		utimensat(AT_FDCWD, "/mnt/mmap", oldts, 0);
	}
	dst = open("/mnt/mmap", O_RDWR);
	check(dst >= 0, "open mmap file");
	if (dst >= 0) {
		char *m = mmap(NULL, 9, PROT_READ | PROT_WRITE, MAP_SHARED, dst, 0);
		check(m != MAP_FAILED, "mmap file");
		if (m != MAP_FAILED) {
			struct stat after;

			check(memcmp(m, "mmap-data", 9) == 0, "mmap contents");
			m[0] = 'M';
			check(msync(m, 9, MS_SYNC) == 0, "msync mmap");
			check(stat("/mnt/mmap", &after) == 0 && after.st_mtime > 0,
			      "mmap write updates mtime");
			munmap(m, 9);
			check_file("/mnt/mmap", "Mmap-data");
		}
		close(dst);
	}

	write_file("/mnt/sigbus", "");
	dst = open("/mnt/sigbus", O_RDWR);
	check(dst >= 0, "open sigbus file");
	if (dst >= 0) {
		check(ftruncate(dst, 4096) == 0, "ftruncate sigbus file");
		char *m = mmap(NULL, 8192, PROT_READ, MAP_SHARED, dst, 0);
		check(m != MAP_FAILED, "mmap beyond EOF");
		if (m != MAP_FAILED) {
			pid_t pid = fork();
			int status;

			if (pid == 0) {
				volatile char c = m[4096];
				(void)c;
				_exit(0);
			}
			check(waitpid(pid, &status, 0) == pid, "wait sigbus child");
			check(WIFSIGNALED(status) && WTERMSIG(status) == SIGBUS,
			      "mmap beyond EOF raises SIGBUS");
			munmap(m, 8192);
		}
		close(dst);
	}

	write_file("/mnt/seek", "");
	dst = open("/mnt/seek", O_RDWR);
	check(dst >= 0, "open seek file");
	if (dst >= 0) {
		check(ftruncate(dst, 8192) == 0, "ftruncate sparse seek file");
		errno = 0;
		check(lseek(dst, 0, SEEK_DATA) < 0 && errno == ENXIO,
		      "SEEK_DATA sparse hole");
		check(lseek(dst, 0, SEEK_HOLE) == 0, "SEEK_HOLE sparse file");
		check(lseek(dst, 0, SEEK_SET) == 0, "SEEK_SET");
		check(lseek(dst, 0, SEEK_END) == 8192, "SEEK_END");
		check(pwrite(dst, "seek", 4, 0) == 4, "write seek data");
		check(lseek(dst, 0, SEEK_DATA) == 0, "SEEK_DATA first page");
		memset(buf, 'S', 8192);
		check(pwrite(dst, buf, 8192, 0) == 8192, "write seek hole data");
		check(fallocate(dst, FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE,
				4096, 4096) == 0, "punch seek hole");
		check(lseek(dst, 0, SEEK_HOLE) == 4096, "SEEK_HOLE after punch");
		errno = 0;
		check(lseek(dst, 4096, SEEK_DATA) < 0 && errno == ENXIO,
		      "SEEK_DATA after trailing hole");
		close(dst);
	}

	write_file("/mnt/trunc", "");
	dst = open("/mnt/trunc", O_RDWR);
	check(dst >= 0, "open truncate file");
	if (dst >= 0) {
		memset(buf, 'A', 8192);
		check(write(dst, buf, 8192) == 8192, "write truncate file");
		check(ftruncate(dst, 5000) == 0, "ftruncate partial page");
		char *m = mmap(NULL, 8192, PROT_READ, MAP_SHARED, dst, 0);
		check(m != MAP_FAILED, "mmap partial page");
		if (m != MAP_FAILED) {
			check(m[4096] == 'A' && m[4999] == 'A',
			      "truncate keeps data before EOF");
			check(m[5000] == 0, "truncate zeros after EOF");
			munmap(m, 8192);
		}
		close(dst);
	}

	write_file("/mnt/ra", "rename-data");
	write_file("/mnt/rb", "old-data");
	check(rename("/mnt/ra", "/mnt/rb") == 0, "rename overwrite");
	check_file("/mnt/rb", "rename-data");
	check(access("/mnt/ra", F_OK) < 0 && errno == ENOENT, "rename removed src");

	write_file("/mnt/nr1", "norplace");
	write_file("/mnt/nr2", "existing");
	check(syscall(SYS_renameat2, AT_FDCWD, "/mnt/nr1", AT_FDCWD, "/mnt/nr2",
		      RENAME_NOREPLACE) < 0 && errno == EEXIST,
	      "RENAME_NOREPLACE rejects existing");
	check_file("/mnt/nr2", "existing");

	mkdir("/mnt/d1", 0700);
	write_file("/mnt/d1/child", "dir-data");
	check(rename("/mnt/d1", "/mnt/d2") == 0, "rename directory");
	check_file("/mnt/d2/child", "dir-data");
	mkdir("/mnt/d3", 0700);
	mkdir("/mnt/d3/sub", 0700);
	check(rmdir("/mnt/d3") < 0 && errno == ENOTEMPTY,
	      "rmdir non-empty directory");
	check(rename("/mnt/d2", "/mnt/d2/child") < 0 && errno == EINVAL,
	      "rename directory into itself");
	rmdir("/mnt/d3/sub");
	rmdir("/mnt/d3");
	unlink("/mnt/d2/child");
	rmdir("/mnt/d2");

	check(symlink("target", "/mnt/sym") == 0, "symlink");
	check(readlink("/mnt/sym", buf, sizeof(buf)) == 6 &&
	      memcmp(buf, "target", 6) == 0, "readlink");
	check(lstat("/mnt/sym", &st) == 0 && S_ISLNK(st.st_mode), "lstat symlink");
	check(unlink("/mnt/sym") == 0, "unlink symlink");

	write_file("/mnt/link1", "link-data");
	check(link("/mnt/link1", "/mnt/link2") == 0, "hardlink");
	check(stat("/mnt/link1", &st) == 0 && st.st_nlink == 2, "hardlink nlink");
	check(unlink("/mnt/link1") == 0, "unlink original");
	check_file("/mnt/link2", "link-data");
	check(unlink("/mnt/link2") == 0, "unlink second link");

	check(statfs("/mnt", &sfs) == 0, "statfs");
	unlink("/mnt/src");
	unlink("/mnt/dst");
	unlink("/mnt/mmap");
	unlink("/mnt/sigbus");
	unlink("/mnt/seek");
	unlink("/mnt/trunc");
	unlink("/mnt/nr1");
	unlink("/mnt/nr2");
	printf("=== VFS RESULT: %s (%d failures) ===\n",
	       failures ? "FAIL" : "PASS", failures);
	return failures ? 1 : 0;
}
