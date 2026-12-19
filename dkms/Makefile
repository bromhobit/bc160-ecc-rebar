# SPDX-License-Identifier: GPL-2.0
obj-m += bc160_rebar.o
ccflags-y += -Wall -Werror

KDIR ?= /lib/modules/$(shell uname -r)/build
PWD  := $(CURDIR)
LLVM_FLAG := $(if $(shell grep -q '^CONFIG_CC_IS_CLANG=y' $(KDIR)/.config 2>/dev/null && echo y),LLVM=1,)

all:
	$(MAKE) $(LLVM_FLAG) -C $(KDIR) M=$(PWD) modules

clean:
	$(MAKE) $(LLVM_FLAG) -C $(KDIR) M=$(PWD) clean
