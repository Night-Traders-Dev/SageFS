CC ?= gcc
CFLAGS ?= -O2 -static -pthread -Wall -Wextra
TESTS := test_acl test_tmpfs test_vfs test_vfs2 test_stress

all: $(TESTS)

%: %.c
	$(CC) $(CFLAGS) -o $@ $<

clean:
	rm -f $(TESTS)

.PHONY: all clean
