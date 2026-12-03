#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/xattr.h>
#include <time.h>
#include <unistd.h>

#define FILE_PATH "/mnt/stress"
#define LINK_PATH "/mnt/stress_link"
#define ACL_ACCESS "system.posix_acl_access"
#define ACL_USER_OBJ 0x01
#define ACL_USER 0x02
#define ACL_GROUP_OBJ 0x04
#define ACL_MASK 0x10
#define ACL_OTHER 0x20
#define ACL_UNDEFINED_ID 0xffffffffu

static volatile int stop;
static int failures;
static pthread_mutex_t fail_lock = PTHREAD_MUTEX_INITIALIZER;

struct acl_entry {
	uint16_t tag;
	uint16_t perm;
	uint32_t id;
};

static const struct acl_entry stress_acl[] = {
	{ ACL_USER_OBJ, 6, ACL_UNDEFINED_ID },
	{ ACL_USER, 4, 1000 },
	{ ACL_GROUP_OBJ, 4, ACL_UNDEFINED_ID },
	{ ACL_MASK, 4, ACL_UNDEFINED_ID },
	{ ACL_OTHER, 0, ACL_UNDEFINED_ID },
};

static void fail(const char *what)
{
	pthread_mutex_lock(&fail_lock);
	failures++;
	printf("FAIL: %s (errno=%d %s)\n", what, errno, strerror(errno));
	pthread_mutex_unlock(&fail_lock);
}

static int set_acl(void)
{
	unsigned char buf[4 + 8 * 5];
	uint32_t version = 2;
	int i;

	memcpy(buf, &version, sizeof(version));
	for (i = 0; i < 5; i++) {
		memcpy(buf + 4 + i * 8, &stress_acl[i].tag, sizeof(uint16_t));
		memcpy(buf + 6 + i * 8, &stress_acl[i].perm, sizeof(uint16_t));
		memcpy(buf + 8 + i * 8, &stress_acl[i].id, sizeof(uint32_t));
	}
	return setxattr(FILE_PATH, ACL_ACCESS, buf, sizeof(buf), 0);
}

static uint32_t next_rand(uint32_t *state)
{
	*state = *state * 1103515245 + 12345;
	return *state;
}

static void *writer(void *arg)
{
	uint32_t seed = (uintptr_t)arg + 1;
	char buf[4096];
	int fd = open(FILE_PATH, O_RDWR);

	if (fd < 0) {
		fail("stress writer open");
		return NULL;
	}
	memset(buf, 'W', sizeof(buf));
	while (!stop) {
		off_t off = (next_rand(&seed) % (2 * 1024 * 1024)) & ~4095;
		size_t len = 4096;

		if (pwrite(fd, buf, len, off) != (ssize_t)len)
			fail("stress pwrite");
		if ((next_rand(&seed) & 31) == 0)
			fsync(fd);
	}
	close(fd);
	return NULL;
}

static void *reader(void *arg)
{
	uint32_t seed = (uintptr_t)arg + 7;
	char buf[8192];
	int fd = open(FILE_PATH, O_RDONLY);

	if (fd < 0) {
		fail("stress reader open");
		return NULL;
	}
	while (!stop) {
		off_t off = (next_rand(&seed) % (2 * 1024 * 1024)) & ~4095;
		size_t len = 1 + next_rand(&seed) % 8192;

		if (pread(fd, buf, len, off) < 0)
			fail("stress pread");
	}
	close(fd);
	return NULL;
}

static void *truncator(void *arg)
{
	uint32_t seed = (uintptr_t)arg + 13;
	int fd = open(FILE_PATH, O_RDWR);

	if (fd < 0) {
		fail("stress truncator open");
		return NULL;
	}
	while (!stop) {
		off_t size = next_rand(&seed) % (2 * 1024 * 1024);

		if (ftruncate(fd, size) < 0)
			fail("stress ftruncate");
		if ((next_rand(&seed) & 7) == 0)
			usleep(1000);
	}
	close(fd);
	return NULL;
}

static void *fallocator(void *arg)
{
	uint32_t seed = (uintptr_t)arg + 19;
	int fd = open(FILE_PATH, O_RDWR);

	if (fd < 0) {
		fail("stress fallocator open");
		return NULL;
	}
	while (!stop) {
		off_t off = (next_rand(&seed) % (2 * 1024 * 1024)) & ~4095;
		off_t len = 4096 << (next_rand(&seed) % 3);
		int mode;

		switch (next_rand(&seed) % 3) {
		case 0:
			mode = 0;
			break;
		case 1:
			mode = FALLOC_FL_ZERO_RANGE;
			break;
		default:
			mode = FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE;
			break;
		}
		if (fallocate(fd, mode, off, len) < 0 && errno != ENOSPC)
			fail("stress fallocate");
	}
	close(fd);
	return NULL;
}

static void *xattr_thread(void *arg)
{
	uint32_t seed = (uintptr_t)arg + 23;
	char buf[64];

	while (!stop) {
		if ((next_rand(&seed) & 1) == 0) {
			if (setxattr(FILE_PATH, "user.stress", "value", 5, 0) < 0)
				fail("stress setxattr");
		} else {
			if (getxattr(FILE_PATH, "user.stress", buf, sizeof(buf)) < 0 &&
			    errno != ENODATA)
				fail("stress getxattr");
		}
		if (listxattr(FILE_PATH, buf, sizeof(buf)) < 0)
			fail("stress listxattr");
	}
	return NULL;
}

static void *acl_thread(void *arg)
{
	uint32_t seed = (uintptr_t)arg + 29;
	char buf[256];

	while (!stop) {
		if ((next_rand(&seed) & 1) == 0) {
			if (set_acl() < 0)
				fail("stress set ACL");
		} else {
			if (getxattr(FILE_PATH, ACL_ACCESS, buf, sizeof(buf)) < 0 &&
			    errno != ENODATA)
				fail("stress get ACL");
		}
		if ((next_rand(&seed) & 7) == 0 &&
		    removexattr(FILE_PATH, ACL_ACCESS) < 0 && errno != ENODATA)
			fail("stress remove ACL");
	}
	return NULL;
}

static void *stat_thread(void *arg)
{
	(void)arg;
	while (!stop) {
		struct stat st;
		int fd = open(FILE_PATH, O_RDONLY);

		if (fd < 0) {
			fail("stress stat open");
			continue;
		}
		if (stat(FILE_PATH, &st) < 0)
			fail("stress stat");
		if (lseek(fd, 0, SEEK_END) < 0)
			fail("stress lseek");
		close(fd);
	}
	return NULL;
}

static void *namespace_thread(void *arg)
{
	uint32_t seed = (uintptr_t)arg + 31;
	char path[64];

	while (!stop) {
		if (link(FILE_PATH, LINK_PATH) == 0) {
			if (unlink(LINK_PATH) < 0)
				fail("stress unlink link");
		} else if (errno != EEXIST) {
			fail("stress link");
		}
		snprintf(path, sizeof(path), "/mnt/sd_%u", next_rand(&seed) % 8);
		if (mkdir(path, 0700) == 0 && rmdir(path) < 0)
			fail("stress rmdir");
	}
	return NULL;
}

static void *file_churn_thread(void *arg)
{
	uint32_t seed = (uintptr_t)arg + 37;
	char path[64];
	char newpath[64];
	char buf[4096];
	int fd;

	memset(buf, 'C', sizeof(buf));
	while (!stop) {
		unsigned int n = next_rand(&seed);

		snprintf(path, sizeof(path), "/mnt/churn_%u", n);
		fd = open(path, O_CREAT | O_EXCL | O_RDWR, 0600);
		if (fd < 0) {
			if (errno != EEXIST)
				fail("stress churn create");
			continue;
		}
		if (write(fd, buf, sizeof(buf)) != (ssize_t)sizeof(buf))
			fail("stress churn write");
		close(fd);
		snprintf(newpath, sizeof(newpath), "/mnt/churn_r_%u", n);
		if (rename(path, newpath) < 0)
			fail("stress churn rename");
		if (unlink(newpath) < 0)
			fail("stress churn unlink");
	}
	return NULL;
}

static void *symlink_thread(void *arg)
{
	uint32_t seed = (uintptr_t)arg + 41;
	char path[64];
	char buf[64];

	while (!stop) {
		snprintf(path, sizeof(path), "/mnt/sym_%u", next_rand(&seed));
		if (symlink(FILE_PATH, path) == 0) {
			if (readlink(path, buf, sizeof(buf)) < 0)
				fail("stress readlink");
			if (unlink(path) < 0)
				fail("stress unlink symlink");
		} else if (errno != EEXIST) {
			fail("stress symlink");
		}
	}
	return NULL;
}

int main(int argc, char **argv)
{
	pthread_t threads[11];
	int seconds = 8;
	int fd;

	if (argc > 1) {
		seconds = atoi(argv[1]);
		if (seconds < 1)
			seconds = 1;
	}

	fd = open(FILE_PATH, O_CREAT | O_RDWR | O_TRUNC, 0600);
	if (fd < 0) {
		perror("create stress file");
		return 1;
	}
	if (ftruncate(fd, 1024 * 1024) < 0) {
		perror("ftruncate stress file");
		close(fd);
		return 1;
	}
	close(fd);

	pthread_create(&threads[0], NULL, writer, (void *)1);
	pthread_create(&threads[1], NULL, writer, (void *)2);
	pthread_create(&threads[2], NULL, reader, (void *)3);
	pthread_create(&threads[3], NULL, truncator, (void *)4);
	pthread_create(&threads[4], NULL, fallocator, (void *)5);
	pthread_create(&threads[5], NULL, xattr_thread, (void *)6);
	pthread_create(&threads[6], NULL, acl_thread, (void *)7);
	pthread_create(&threads[7], NULL, stat_thread, (void *)8);
	pthread_create(&threads[8], NULL, namespace_thread, (void *)9);
	pthread_create(&threads[9], NULL, file_churn_thread, (void *)10);
	pthread_create(&threads[10], NULL, symlink_thread, (void *)11);

	sleep(seconds);
	stop = 1;
	for (int i = 0; i < 11; i++)
		pthread_join(threads[i], NULL);

	removexattr(FILE_PATH, ACL_ACCESS);
	removexattr(FILE_PATH, "user.stress");
	unlink(LINK_PATH);
	unlink(FILE_PATH);
	printf("=== STRESS RESULT: %s (%d failures) ===\n",
	       failures ? "FAIL" : "PASS", failures);
	return failures ? 1 : 0;
}
