CC ?= gcc
CFLAGS ?= -O2 -Wall -Werror -fPIC
LDFLAGS ?= -shared -Wl,--version-script=vaapi_igpu_shim.ver
LDLIBS ?= -ldl

all: libvaapi_igpu_shim.so

libvaapi_igpu_shim.so: vaapi_igpu_shim.c vaapi_igpu_shim.ver
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ vaapi_igpu_shim.c $(LDLIBS)

clean:
	rm -f libvaapi_igpu_shim.so

.PHONY: all clean
