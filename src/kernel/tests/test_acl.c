#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <sys/xattr.h>
#include <unistd.h>

#define ACL_ACCESS "system.posix_acl_access"
#define ACL_DEFAULT "system.posix_acl_default"
#define ACL_USER_OBJ 0x01
#define ACL_USER 0x02
#define ACL_GROUP_OBJ 0x04
#define ACL_MASK 0x10
#define ACL_OTHER 0x20
#define ACL_UNDEFINED_ID 0xffffffffu

struct acl_entry {
	uint16_t tag;
	uint16_t perm;
	uint32_t id;
};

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

static int write_acl(const char *path, const char *name,
		     const struct acl_entry *entries, int count)
{
	unsigned char buf[4 + 8 * 8];
	uint32_t version = 2;
	int i;

	if (count > 8)
		return -1;
	memcpy(buf, &version, sizeof(version));
	for (i = 0; i < count; i++) {
		memcpy(buf + 4 + i * 8, &entries[i].tag, sizeof(uint16_t));
		memcpy(buf + 6 + i * 8, &entries[i].perm, sizeof(uint16_t));
		memcpy(buf + 8 + i * 8, &entries[i].id, sizeof(uint32_t));
	}
	return setxattr(path, name, buf, 4 + count * 8, 0);
}

static int child_can(const char *path, int write_access)
{
	pid_t pid = fork();
	int status;

	if (pid < 0)
		return -1;
	if (pid == 0) {
		int fd;
		if (setgid(1000) || setuid(1000))
			_exit(2);
		fd = open(path, write_access ? O_WRONLY : O_RDONLY);
		if (fd >= 0)
			close(fd);
		_exit(fd >= 0 ? 0 : 1);
	}
	if (waitpid(pid, &status, 0) != pid)
		return -1;
	return WIFEXITED(status) ? WEXITSTATUS(status) : -1;
}

static int list_has(const char *path, const char *name)
{
	char buf[4096];
	ssize_t len = listxattr(path, buf, sizeof(buf));
	ssize_t off = 0;

	if (len < 0)
		return 0;
	while (off < len) {
		size_t n = strlen(buf + off) + 1;
		if (strcmp(buf + off, name) == 0)
			return 1;
		off += n;
	}
	return 0;
}

static int acl_has_user(const char *path, const char *name, uint32_t id)
{
	unsigned char buf[4096];
	ssize_t len = getxattr(path, name, buf, sizeof(buf));
	ssize_t off;

	if (len < 4)
		return 0;
	for (off = 4; off + 8 <= len; off += 8) {
		uint16_t tag;
		uint32_t eid;

		memcpy(&tag, buf + off, sizeof(tag));
		memcpy(&eid, buf + off + 4, sizeof(eid));
		if (tag == ACL_USER && eid == id)
			return 1;
	}
	return 0;
}

static int access_sz(const char *path, const char *name)
{
	char buf[4096];
	return getxattr(path, name, buf, sizeof(buf));
}

static unsigned long free_blocks(void)
{
	struct statfs sfs;

	if (statfs("/mnt", &sfs) != 0)
		return 0;
	return sfs.f_bfree;
}

int main(void)
{
	const struct acl_entry access_acl[] = {
		{ ACL_USER_OBJ, 6, ACL_UNDEFINED_ID },
		{ ACL_USER, 4, 1000 },
		{ ACL_GROUP_OBJ, 4, ACL_UNDEFINED_ID },
		{ ACL_MASK, 4, ACL_UNDEFINED_ID },
		{ ACL_OTHER, 0, ACL_UNDEFINED_ID },
	};
	const struct acl_entry default_acl[] = {
		{ ACL_USER_OBJ, 7, ACL_UNDEFINED_ID },
		{ ACL_USER, 4, 1000 },
		{ ACL_GROUP_OBJ, 4, ACL_UNDEFINED_ID },
		{ ACL_MASK, 4, ACL_UNDEFINED_ID },
		{ ACL_OTHER, 0, ACL_UNDEFINED_ID },
	};
	struct stat st;
	unsigned long base;
	int fd;
	int ret;

	unlink("/mnt/f");
	fd = open("/mnt/f", O_CREAT | O_RDWR, 0600);
	check(fd >= 0, "create file");
	if (fd >= 0) {
		check(write(fd, "x", 1) == 1, "write file");
		close(fd);
	}
	base = free_blocks();

	check(child_can("/mnt/f", 0) == 1, "child denied before ACL");
	check(write_acl("/mnt/f", ACL_ACCESS, access_acl, 5) == 0,
	      "set access ACL");
	check(free_blocks() == base - 1, "access ACL is charged");
	check(stat("/mnt/f", &st) == 0 && (st.st_mode & 0777) == 0640,
	      "access ACL updates mode");
	check(access_sz("/mnt/f", ACL_ACCESS) > 0, "get access ACL");
	check(acl_has_user("/mnt/f", ACL_ACCESS, 1000), "access ACL has uid 1000");
	check(list_has("/mnt/f", ACL_ACCESS), "listxattr has access ACL");
	check(child_can("/mnt/f", 0) == 0, "child allowed read by ACL");
	check(child_can("/mnt/f", 1) == 1, "child denied write by ACL");

	ret = chmod("/mnt/f", 0600);
	check(ret == 0, "chmod with ACL");
	check(access_sz("/mnt/f", ACL_ACCESS) > 0, "chmod keeps access ACL");
	check(child_can("/mnt/f", 0) == 1, "chmod mask denies child read");
	check(removexattr("/mnt/f", ACL_ACCESS) == 0, "remove access ACL");
	check(access_sz("/mnt/f", ACL_ACCESS) < 0 && errno == ENODATA,
	      "access ACL removed");
	check(free_blocks() == base, "access ACL block is freed");

	mkdir("/mnt/d", 0755);
	check(write_acl("/mnt/d", ACL_DEFAULT, default_acl, 5) == 0,
	      "set default ACL");
	check(free_blocks() == base - 1, "default ACL is charged");
	check(list_has("/mnt/d", ACL_DEFAULT), "listxattr has default ACL");
	unlink("/mnt/d/new");
	fd = open("/mnt/d/new", O_CREAT | O_RDWR, 0666);
	check(fd >= 0, "create file under default ACL");
	if (fd >= 0)
		close(fd);
	check(access_sz("/mnt/d/new", ACL_ACCESS) > 0,
	      "default ACL inherited as access ACL");
	check(free_blocks() == base - 2, "inherited access ACL is charged");
	check(acl_has_user("/mnt/d/new", ACL_ACCESS, 1000),
	      "inherited ACL has uid 1000");
	check(child_can("/mnt/d/new", 0) == 0,
	      "child allowed read by inherited ACL");

	rmdir("/mnt/d/sub");
	mkdir("/mnt/d/sub", 0755);
	check(access_sz("/mnt/d/sub", ACL_DEFAULT) > 0,
	      "default ACL inherited by subdirectory");
	check(access_sz("/mnt/d/sub", ACL_ACCESS) > 0,
	      "subdirectory inherited access ACL");
	check(free_blocks() == base - 4,
	      "subdirectory inherited ACLs are charged");
	check(child_can("/mnt/d/sub", 0) == 0,
	      "child allowed read on subdirectory");

	unlink("/mnt/d/new");
	unlink("/mnt/f");
	rmdir("/mnt/d/sub");
	rmdir("/mnt/d");
	check(free_blocks() == base + 1, "ACL blocks are freed on cleanup");

	printf("=== ACL RESULT: %s (%d failures) ===\n",
	       failures ? "FAIL" : "PASS", failures);
	return failures ? 1 : 0;
}
