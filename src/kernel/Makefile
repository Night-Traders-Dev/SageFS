obj-m += sagefs.o

all:
	make -C /lib/modules/$(shell uname -r)/build M=$(CURDIR) modules

clean:
	make -C /lib/modules/$(shell uname -r)/build M=$(CURDIR) clean

modules_install:
	make -C /lib/modules/$(shell uname -r)/build M=$(CURDIR) modules_install

install:
	sudo insmod sagefs.ko

uninstall:
	sudo rmmod sagefs