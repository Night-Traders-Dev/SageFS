#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/syscall.h>
#include <sys/sysmacros.h>
#include <sys/xattr.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

static int failures;

static void check(int cond, const char *what)
{
	if (!cond) {
		fprintf(stderr, "FAIL: %s (errno=%d: %s)\n",
			what, errno, strerror(errno));
		failures++;
	}
}

static int mount_sagefs(const char *target, const char *opts)
{
	return mount("none", target, "sagefs", 0, opts);
}

static int mounts_contain(const char *target, const char *needle)
{
	char line[1024];
	FILE *f = fopen("/proc/self/mounts", "r");

	if (!f)
		return 0;

	while (fgets(line, sizeof(line), f)) {
		if (strstr(line, target) && strstr(line, needle)) {
			fclose(f);
			return 1;
		}
	}
	fclose(f);
	return 0;
}

static void child_tmp_workload(void)
{
	char path[] = "/tmp/sagefs-XXXXXX";
	int fd;

	if (setgid(1000) || setuid(1000))
		_exit(10);

	fd = mkstemp(path);
	if (fd < 0)
		_exit(11);
	if (write(fd, "tmp", 3) != 3)
		_exit(12);
	close(fd);

	if (rename(path, "/tmp/sagefs-renamed") != 0)
		_exit(13);
	if (unlink("/tmp/sagefs-renamed") != 0)
		_exit(14);

	_exit(0);
}

static void limit_race_child(int read_fd, int kind, int index)
{
	char byte;
	char path[64];
	char buf[4096];
	int err;
	int fd;

	if (read(read_fd, &byte, 1) != 1)
		_exit(2);

	if (kind == 0) {
		snprintf(path, sizeof(path), "/mnt16/sym%d", index);
		if (symlink("target", path) == 0)
			_exit(0);
		_exit(errno == ENOSPC ? 1 : 2);
	}

	snprintf(path, sizeof(path), "/mnt16/data%d", index);
	fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0600);
	if (fd < 0)
		_exit(errno == ENOSPC ? 1 : 2);

	memset(buf, 'x', sizeof(buf));
	for (off_t off = 0; off < 32768; off += sizeof(buf)) {
		if (pwrite(fd, buf, sizeof(buf), off) == sizeof(buf))
			continue;
		err = errno;
		close(fd);
		_exit(err == ENOSPC ? 1 : 2);
	}

	close(fd);
	_exit(0);
}

static void concurrent_limit_test(void)
{
	const int max_blocks = 8;
	const int symlinks = 8;
	const int writes = 8;
	const int iterations = 64;
	const int children = symlinks + writes;
	int iter;

	check(mkdir("/mnt16", 0755) == 0, "create /mnt16");
	for (iter = 0; iter < iterations; iter++) {
		unsigned long pages = 0;
		unsigned long links = 0;
		int pipefd[2];
		int status;
		int unexpected = 0;
		int spawned = 0;
		int i;

		if (mount_sagefs("/mnt16", "size=32768,nr_inodes=64") != 0) {
			check(0, "mount concurrent limit filesystem");
			continue;
		}
		if (pipe(pipefd) != 0) {
			check(0, "create concurrent limit pipe");
			umount("/mnt16");
			continue;
		}

		for (i = 0; i < children; i++) {
			pid_t pid = fork();

			if (pid == 0) {
				close(pipefd[1]);
				limit_race_child(pipefd[0], i < symlinks, i);
			}
			if (pid < 0) {
				check(0, "fork concurrent limit child");
				break;
			}
			spawned++;
		}

		close(pipefd[0]);
		if (write(pipefd[1], "0123456789abcdef", spawned) != spawned)
			check(0, "start concurrent limit children");
		close(pipefd[1]);

		for (i = 0; i < spawned; i++) {
			if (wait(&status) < 0) {
				check(0, "wait concurrent limit child");
				unexpected++;
			} else if (!WIFEXITED(status) ||
				   (WEXITSTATUS(status) != 0 &&
				    WEXITSTATUS(status) != 1)) {
				unexpected++;
			}
		}

		for (i = 0; i < writes; i++) {
			char path[64];
			struct stat st;
			int fd;

			snprintf(path, sizeof(path), "/mnt16/data%d", i);
			fd = open(path, O_RDONLY);
			if (fd < 0)
				continue;
			if (fstat(fd, &st) == 0)
				pages += st.st_size / 4096;
			close(fd);
		}
		for (i = 0; i < symlinks; i++) {
			char path[64];
			struct stat st;

			snprintf(path, sizeof(path), "/mnt16/sym%d", i);
			if (lstat(path, &st) == 0)
				links++;
		}

		check(unexpected == 0, "concurrent limit children exited cleanly");
		check(pages + links <= max_blocks,
		      "concurrent metadata/data allocation stays within size");
		check(pages + links > 0,
		      "concurrent limit allows at least one block");
		check(umount("/mnt16") == 0, "unmount concurrent limit filesystem");
	}
	check(rmdir("/mnt16") == 0, "remove /mnt16");
}

static void child_permission_checks(void)
{
	int fd;

	if (setgid(1000) || setuid(1000))
		_exit(2);

	errno = 0;
	if (unlink("/mnt/root-owned") == 0 || errno != EPERM)
		_exit(3);

	fd = open("/mnt/rootdir/child", O_CREAT | O_WRONLY, 0600);
	if (fd >= 0 || errno != EACCES)
		_exit(4);
	if (fd >= 0)
		close(fd);

	fd = open("/mnt/user-owned", O_CREAT | O_EXCL | O_WRONLY, 0600);
	if (fd < 0)
		_exit(5);
	if (write(fd, "x", 1) != 1)
		_exit(6);
	close(fd);

	if (unlink("/mnt/user-owned") != 0)
		_exit(7);

	_exit(0);
}

int main(void)
{
	struct stat st;
	struct statfs sfs;
	pid_t pid;
	int status;
	int fd;

	check(stat("/mnt", &st) == 0, "stat default mount");
	check((st.st_mode & 07777) == 01777, "default root mode is 1777");
	check(st.st_uid == 0 && st.st_gid == 0, "default root owner is root");

	fd = open("/mnt/root-owned", O_CREAT | O_EXCL | O_WRONLY, 0644);
	check(fd >= 0, "create root-owned file");
	if (fd >= 0) {
		check(write(fd, "x", 1) == 1, "write root-owned file");
		close(fd);
	}
	check(mkdir("/mnt/rootdir", 0755) == 0, "create root-owned directory");

	pid = fork();
	check(pid >= 0, "fork permission test");
	if (pid == 0)
		child_permission_checks();
	if (pid > 0) {
		check(waitpid(pid, &status, 0) == pid, "wait permission test");
		check(WIFEXITED(status) && WEXITSTATUS(status) == 0,
		      "sticky-bit and permission enforcement");
	}

	check(mkdir("/mnt2", 0755) == 0, "create /mnt2");
	check(mount_sagefs("/mnt2",
			   "size=1M,nr_inodes=32,mode=0700,uid=1234,gid=5678") == 0,
	      "mount with mode/uid/gid");
	check(stat("/mnt2", &st) == 0, "stat custom mount");
	check((st.st_mode & 07777) == 0700, "mode=0700 applied");
	check(st.st_uid == 1234 && st.st_gid == 5678, "uid/gid applied");
	check(statfs("/mnt2", &sfs) == 0, "statfs custom mount");
	check(sfs.f_blocks == 256, "size=1M block count");
	check(sfs.f_files == 32, "nr_inodes=32 inode count");
	check(mounts_contain("/mnt2", "mode=0700"), "show_options mode");
	check(mounts_contain("/mnt2", "uid=1234"), "show_options uid");
	check(mounts_contain("/mnt2", "gid=5678"), "show_options gid");
	check(umount("/mnt2") == 0, "unmount /mnt2");

	check(mkdir("/mnt3", 0755) == 0, "create /mnt3");
	check(mount_sagefs("/mnt3", "nr_blocks=64,noswap") == 0,
	      "mount with nr_blocks/noswap");
	check(statfs("/mnt3", &sfs) == 0, "statfs nr_blocks mount");
	check(sfs.f_blocks == 64, "nr_blocks=64 block count");
	check(mounts_contain("/mnt3", "noswap"), "show_options noswap");
	check(umount("/mnt3") == 0, "unmount /mnt3");

	check(mkdir("/mnt4", 0755) == 0, "create /mnt4");
	check(mount_sagefs("/mnt4", "size=0,nr_inodes=8") == 0,
	      "mount with unlimited size");
	check(statfs("/mnt4", &sfs) == 0, "statfs unlimited mount");
	check(sfs.f_blocks == 0 && sfs.f_files == 8,
	      "size=0 reports unlimited blocks");
	fd = open("/mnt4/file", O_CREAT | O_EXCL | O_WRONLY, 0600);
	check(fd >= 0, "write with unlimited size");
	if (fd >= 0) {
		check(write(fd, "x", 1) == 1, "write unlimited file");
		close(fd);
	}
	check(unlink("/mnt4/file") == 0, "unlink unlimited file");
	check(umount("/mnt4") == 0, "unmount /mnt4");
	check(rmdir("/mnt4") == 0, "remove /mnt4");

	check(mkdir("/mnt5", 0755) == 0, "create /mnt5");
	check(mount_sagefs("/mnt5", "size=50%,nr_inodes=8") == 0,
	      "mount with percentage size");
	check(statfs("/mnt5", &sfs) == 0, "statfs percentage mount");
	check(sfs.f_blocks > 0, "size=50% resolves to blocks");
	check(umount("/mnt5") == 0, "unmount /mnt5");
	check(rmdir("/mnt5") == 0, "remove /mnt5");

	check(mkdir("/mnt6", 0755) == 0, "create /mnt6");
	check(mount_sagefs("/mnt6", "size=1M,nr_inodes=32") == 0,
	      "mount remount test filesystem");
	check(statfs("/mnt6", &sfs) == 0, "statfs before remount");
	check(sfs.f_blocks == 256 && sfs.f_files == 32,
	      "initial remount limits");
	check(mount(NULL, "/mnt6", NULL, MS_REMOUNT, "size=2M,nr_inodes=64") == 0,
	      "remount size and inode limits");
	check(statfs("/mnt6", &sfs) == 0, "statfs after remount");
	check(sfs.f_blocks == 512 && sfs.f_files == 64,
	      "remounted limits applied");
	fd = open("/mnt6/file", O_CREAT | O_EXCL | O_WRONLY, 0600);
	check(fd >= 0, "create file for remount limit test");
	if (fd >= 0) {
		char buf[4096];
		int i;
		int ok = 1;

		memset(buf, 'x', sizeof(buf));
		for (i = 0; i < 128; i++)
			if (write(fd, buf, sizeof(buf)) != sizeof(buf))
				ok = 0;
		check(ok, "write 512K for remount limit test");
		close(fd);
	}
	errno = 0;
	check(mount(NULL, "/mnt6", NULL, MS_REMOUNT, "size=256K") != 0 &&
	      errno == EINVAL, "reject remount below current usage");
	check(statfs("/mnt6", &sfs) == 0 && sfs.f_blocks == 512,
	      "failed remount leaves limits unchanged");
	errno = 0;
	check(mount(NULL, "/mnt6", NULL, MS_REMOUNT, "nr_inodes=1") != 0 &&
	      errno == EINVAL, "reject remount below current inode usage");
	check(statfs("/mnt6", &sfs) == 0 && sfs.f_files == 64,
	      "failed inode remount leaves limits unchanged");
	errno = 0;
	check(mount(NULL, "/mnt6", NULL, MS_REMOUNT, "noswap") != 0 &&
	      errno == EINVAL, "reject enabling noswap on remount");
	check(mount(NULL, "/mnt6", NULL, MS_REMOUNT, "size=0") == 0,
	      "remount to unlimited size");
	check(statfs("/mnt6", &sfs) == 0 && sfs.f_blocks == 0,
	      "remount size=0 reports unlimited blocks");
	check(mount(NULL, "/mnt6", NULL, MS_REMOUNT, "size=2M") == 0,
	      "remount from unlimited to a finite size");
	check(statfs("/mnt6", &sfs) == 0 && sfs.f_blocks == 512,
	      "remount finite size applied");
	check(mount(NULL, "/mnt6", NULL, MS_REMOUNT, "nr_inodes=0") == 0,
	      "remount to unlimited inodes");
	check(statfs("/mnt6", &sfs) == 0 && sfs.f_files == 0,
	      "remount nr_inodes=0 reports unlimited inodes");
	check(mount(NULL, "/mnt6", NULL, MS_REMOUNT, "nr_inodes=64") == 0,
	      "remount from unlimited inodes");
	check(statfs("/mnt6", &sfs) == 0 && sfs.f_files == 64,
	      "remount inode limit applied");
	errno = 0;
	check(mount(NULL, "/mnt6", NULL, MS_REMOUNT, "mode=0700") != 0 &&
	      errno == EINVAL, "reject root mode change on remount");
	errno = 0;
	check(mount(NULL, "/mnt6", NULL, MS_REMOUNT, "uid=1234") != 0 &&
	      errno == EINVAL, "reject root uid change on remount");
	errno = 0;
	check(mount(NULL, "/mnt6", NULL, MS_REMOUNT, "gid=1234") != 0 &&
	      errno == EINVAL, "reject root gid change on remount");
	check(unlink("/mnt6/file") == 0, "unlink remount test file");
	check(umount("/mnt6") == 0, "unmount /mnt6");
	check(rmdir("/mnt6") == 0, "remove /mnt6");

	check(mkdir("/mnt7", 0755) == 0, "create /mnt7");
	check(mount_sagefs("/mnt7", "size=50") == 0,
	      "mount with sub-page size");
	check(statfs("/mnt7", &sfs) == 0 && sfs.f_blocks == 1,
	      "sub-page size rounds up to one block");
	check(umount("/mnt7") == 0, "unmount /mnt7");
	check(rmdir("/mnt7") == 0, "remove /mnt7");

	check(mkdir("/mnt8", 0755) == 0, "create /mnt8");
	check(mount_sagefs("/mnt8", "size=4097") == 0,
	      "mount with non-page-aligned size");
	check(statfs("/mnt8", &sfs) == 0 && sfs.f_blocks == 2,
	      "non-page-aligned size rounds up");
	check(umount("/mnt8") == 0, "unmount /mnt8");
	check(rmdir("/mnt8") == 0, "remove /mnt8");

	check(mkdir("/mnt9", 0755) == 0, "create /mnt9");
	check(mount_sagefs("/mnt9", "size=4096,nr_inodes=8") == 0,
	      "mount symlink accounting filesystem");
	check(statfs("/mnt9", &sfs) == 0 && sfs.f_bfree == 1,
	      "initial symlink accounting free blocks");
	check(symlink("target", "/mnt9/sym1") == 0, "create accounted symlink");
	check(statfs("/mnt9", &sfs) == 0 && sfs.f_bfree == 0,
	      "symlink page charged against size");
	errno = 0;
	check(symlink("target", "/mnt9/sym2") != 0 && errno == ENOSPC,
	      "size limit applies to symlink pages");
	check(unlink("/mnt9/sym1") == 0, "unlink accounted symlink");
	check(statfs("/mnt9", &sfs) == 0 && sfs.f_bfree == 1,
	      "symlink page freed");
	check(symlink("target", "/mnt9/sym2") == 0,
	      "symlink succeeds after space is freed");
	check(unlink("/mnt9/sym2") == 0, "unlink second symlink");
	check(umount("/mnt9") == 0, "unmount /mnt9");
	check(rmdir("/mnt9") == 0, "remove /mnt9");

	check(mkdir("/mnt10", 0755) == 0, "create /mnt10");
	check(mount("none", "/mnt10", "sagefs",
		    MS_NOSUID | MS_NODEV | MS_NOEXEC,
		    "size=1M,nr_inodes=16,mode=1777") == 0,
	      "mount with hardened flags");
	check(mounts_contain("/mnt10", "nosuid") &&
	      mounts_contain("/mnt10", "nodev") &&
	      mounts_contain("/mnt10", "noexec"),
	      "hardened flags are active");
	fd = open("/mnt10/script", O_CREAT | O_EXCL | O_WRONLY, 0755);
	check(fd >= 0, "create noexec script");
	if (fd >= 0) {
		check(write(fd, "#!/bin/sh\nexit 0\n", 18) == 18,
		      "write noexec script");
		close(fd);
	}
	pid = fork();
	check(pid >= 0, "fork noexec test");
	if (pid == 0) {
		execl("/mnt10/script", "script", NULL);
		_exit(errno == EACCES ? 0 : 1);
	}
	if (pid > 0) {
		check(waitpid(pid, &status, 0) == pid, "wait noexec test");
		check(WIFEXITED(status) && WEXITSTATUS(status) == 0,
		      "noexec prevents execution");
	}
	check(mknod("/mnt10/null", S_IFCHR | 0666, makedev(1, 3)) == 0,
	      "create device node");
	errno = 0;
	fd = open("/mnt10/null", O_RDWR);
	check(fd < 0 && errno == EACCES, "nodev prevents device access");
	if (fd >= 0)
		close(fd);
	check(unlink("/mnt10/null") == 0, "unlink device node");
	check(unlink("/mnt10/script") == 0, "unlink noexec script");
	check(umount("/mnt10") == 0, "unmount /mnt10");
	check(rmdir("/mnt10") == 0, "remove /mnt10");

	check(mkdir("/mnt11", 0755) == 0, "create /mnt11");
	check(mount_sagefs("/mnt11", "size=8192,nr_inodes=8") == 0,
	      "mount combined size accounting filesystem");
	check(statfs("/mnt11", &sfs) == 0 && sfs.f_bfree == 2,
	      "initial combined free blocks");
	check(symlink("target", "/mnt11/sym") == 0,
	      "create combined symlink");
	check(statfs("/mnt11", &sfs) == 0 && sfs.f_bfree == 1,
	      "symlink reduces combined free blocks");
	fd = open("/mnt11/file", O_CREAT | O_EXCL | O_WRONLY, 0600);
	check(fd >= 0, "create combined data file");
	if (fd >= 0) {
		char buf[4096];

		memset(buf, 'x', sizeof(buf));
		check(write(fd, buf, sizeof(buf)) == sizeof(buf),
		      "write combined data block");
		check(statfs("/mnt11", &sfs) == 0 && sfs.f_bfree == 0,
		      "symlink and data share the size limit");
		errno = 0;
		check(write(fd, buf, sizeof(buf)) != sizeof(buf) &&
		      errno == ENOSPC,
		      "combined size limit rejects extra data");
		close(fd);
	}
	check(unlink("/mnt11/file") == 0, "unlink combined data file");
	check(statfs("/mnt11", &sfs) == 0 && sfs.f_bfree == 1,
	      "data block freed from combined limit");
	check(unlink("/mnt11/sym") == 0, "unlink combined symlink");
	check(statfs("/mnt11", &sfs) == 0 && sfs.f_bfree == 2,
	      "symlink block freed from combined limit");
	check(umount("/mnt11") == 0, "unmount /mnt11");
	check(rmdir("/mnt11") == 0, "remove /mnt11");

	check(mkdir("/mnt15", 0755) == 0, "create /mnt15");
	check(mount_sagefs("/mnt15", "size=8192,nr_inodes=8") == 0,
	      "mount full non-backed usage filesystem");
	check(statfs("/mnt15", &sfs) == 0 && sfs.f_bfree == 2,
	      "full non-backed usage starts with two free blocks");
	check(symlink("target", "/mnt15/sym1") == 0,
	      "create first full-usage symlink");
	check(symlink("target", "/mnt15/sym2") == 0,
	      "create second full-usage symlink");
	check(statfs("/mnt15", &sfs) == 0 && sfs.f_bfree == 0,
	      "symlinks consume the full size limit");
	fd = open("/mnt15/file", O_CREAT | O_EXCL | O_WRONLY, 0600);
	check(fd >= 0, "create data file at full non-backed usage");
	if (fd >= 0) {
		char buf[4096];

		memset(buf, 'x', sizeof(buf));
		errno = 0;
		check(pwrite(fd, buf, sizeof(buf), 0) < 0 && errno == ENOSPC,
		      "data write rejected when symlinks fill the limit");
		check(unlink("/mnt15/sym1") == 0,
		      "free one symlink from the full limit");
		check(pwrite(fd, buf, sizeof(buf), 0) == sizeof(buf),
		      "data write succeeds after freeing a symlink block");
		check(statfs("/mnt15", &sfs) == 0 && sfs.f_bfree == 0,
		      "data and symlink share the full limit");
		close(fd);
	}
	check(unlink("/mnt15/file") == 0, "unlink full-usage data file");
	check(unlink("/mnt15/sym2") == 0, "unlink full-usage symlink");
	check(statfs("/mnt15", &sfs) == 0 && sfs.f_bfree == 2,
	      "full-usage blocks are freed");
	check(umount("/mnt15") == 0, "unmount /mnt15");
	check(rmdir("/mnt15") == 0, "remove /mnt15");

	concurrent_limit_test();

	check(mkdir("/mnt12", 0755) == 0, "create /mnt12");
	check(mkdir("/mnt13", 0755) == 0, "create /mnt13");
	errno = 0;
	check(mount_sagefs("/mnt13", "size=18446744073709551615%") != 0 &&
	      errno == EINVAL, "reject overflowing percentage size");
	check(rmdir("/mnt13") == 0, "remove /mnt13");
	check(mkdir("/mnt14", 0755) == 0, "create /mnt14");
	check(mount_sagefs("/mnt14",
			   "size=18446744073709551615,nr_inodes=8") == 0,
	      "mount with maximum decimal size");
	check(statfs("/mnt14", &sfs) == 0 && sfs.f_blocks > 0,
	      "maximum decimal size does not wrap to unlimited");
	check(umount("/mnt14") == 0, "unmount /mnt14");
	check(rmdir("/mnt14") == 0, "remove /mnt14");
	check(mount_sagefs("/mnt12", "size=16384,nr_inodes=8") == 0,
	      "mount xattr accounting filesystem");
	fd = open("/mnt12/file", O_CREAT | O_EXCL | O_WRONLY, 0600);
	check(fd >= 0, "create xattr accounting file");
	if (fd >= 0)
		close(fd);
	{
		char big[4096];

		memset(big, 'x', sizeof(big));
		check(setxattr("/mnt12/file", "user.big1", big, sizeof(big), 0) == 0,
		      "set first large xattr");
		check(statfs("/mnt12", &sfs) == 0 && sfs.f_bfree == 2,
		      "first xattr charged against size");
		check(setxattr("/mnt12/file", "user.big2", big, sizeof(big), 0) == 0,
		      "set second large xattr");
		check(statfs("/mnt12", &sfs) == 0 && sfs.f_bfree == 0,
		      "second xattr charged against size");
		errno = 0;
		check(setxattr("/mnt12/file", "user.big3", "x", 1, 0) != 0 &&
		      errno == ENOSPC, "xattr size limit rejects extra xattr");
		check(removexattr("/mnt12/file", "user.big1") == 0,
		      "remove first large xattr");
		check(statfs("/mnt12", &sfs) == 0 && sfs.f_bfree == 2,
		      "first xattr freed");
		check(setxattr("/mnt12/file", "user.big3", "x", 1, 0) == 0,
		      "set xattr after space is freed");
		check(removexattr("/mnt12/file", "user.big2") == 0,
		      "remove second large xattr");
		check(removexattr("/mnt12/file", "user.big3") == 0,
		      "remove small xattr");
		check(statfs("/mnt12", &sfs) == 0 && sfs.f_bfree == 4,
		      "all xattr space freed");
		check(setxattr("/mnt12/file", "user.big1", big, sizeof(big), 0) == 0,
		      "set xattr before replacement");
		check(statfs("/mnt12", &sfs) == 0 && sfs.f_bfree == 2,
		      "replacement path starts charged");
		check(setxattr("/mnt12/file", "user.big1", "x", 1, 0) == 0,
		      "replace large xattr with small value");
		check(statfs("/mnt12", &sfs) == 0 && sfs.f_bfree == 3,
		      "shrinking replacement frees blocks");
		check(setxattr("/mnt12/file", "user.big1", big, sizeof(big), 0) == 0,
		      "grow xattr again");
		check(statfs("/mnt12", &sfs) == 0 && sfs.f_bfree == 2,
		      "growing replacement charges blocks");
		check(removexattr("/mnt12/file", "user.big1") == 0,
		      "remove replacement xattr");
		check(statfs("/mnt12", &sfs) == 0 && sfs.f_bfree == 4,
		      "replacement xattr freed");
	}
	check(unlink("/mnt12/file") == 0, "unlink xattr accounting file");
	fd = open("/mnt12/file2", O_CREAT | O_EXCL | O_WRONLY, 0600);
	check(fd >= 0, "create second xattr file");
	if (fd >= 0)
		close(fd);
	{
		char big[4096];

		memset(big, 'x', sizeof(big));
		check(setxattr("/mnt12/file2", "user.big4", big, sizeof(big), 0) == 0,
		      "set xattr on second file");
		check(statfs("/mnt12", &sfs) == 0 && sfs.f_bfree == 2,
		      "second file xattr charged");
	}
	check(unlink("/mnt12/file2") == 0, "unlink second xattr file");
	check(statfs("/mnt12", &sfs) == 0 && sfs.f_bfree == 4,
	      "unlink frees xattr blocks");
	check(umount("/mnt12") == 0, "unmount /mnt12");
	check(rmdir("/mnt12") == 0, "remove /mnt12");

	check(mount_sagefs("/tmp", "size=32M,nr_inodes=1024,mode=1777") == 0,
	      "mount at /tmp");
	check(stat("/tmp", &st) == 0 && (st.st_mode & 07777) == 01777,
	      "mounted /tmp is sticky world-writable");
	pid = fork();
	check(pid >= 0, "fork /tmp workload");
	if (pid == 0)
		child_tmp_workload();
	if (pid > 0) {
		check(waitpid(pid, &status, 0) == pid, "wait /tmp workload");
		check(WIFEXITED(status) && WEXITSTATUS(status) == 0,
		      "non-root mkstemp/rename/unlink in /tmp");
	}
	check(umount("/tmp") == 0, "unmount /tmp");

	errno = 0;
	check(syscall(SYS_delete_module, "sagefs", O_NONBLOCK) == -1 &&
	      (errno == EBUSY || errno == EAGAIN),
	      "rmmod while mounted fails");

	check(unlink("/mnt/root-owned") == 0, "unlink root-owned file");
	check(rmdir("/mnt/rootdir") == 0, "remove root-owned directory");
	check(rmdir("/mnt2") == 0, "remove /mnt2");
	check(rmdir("/mnt3") == 0, "remove /mnt3");

	printf("=== TMPFS RESULT: %s (%d failures) ===\n",
	       failures ? "FAIL" : "PASS", failures);
	return failures ? 1 : 0;
}
