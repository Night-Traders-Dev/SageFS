#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/statfs.h>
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

	check(unlink("/mnt/root-owned") == 0, "unlink root-owned file");
	check(rmdir("/mnt/rootdir") == 0, "remove root-owned directory");
	check(rmdir("/mnt2") == 0, "remove /mnt2");
	check(rmdir("/mnt3") == 0, "remove /mnt3");

	printf("=== TMPFS RESULT: %s (%d failures) ===\n",
	       failures ? "FAIL" : "PASS", failures);
	return failures ? 1 : 0;
}
