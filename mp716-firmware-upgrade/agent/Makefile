CC ?= cc
CFLAGS ?= -Os
CFLAGS += -std=c99 -Wall -Wextra -Werror
all: mp716-cloud-agent
MP716_WGENC_SRC := wgenc.c
MP716_WGENC_OBJ := wgenc.o

$(MP716_WGENC_OBJ): wgenc.c wgenc.h
	$(CC) $(CFLAGS) $(CPPFLAGS) -o $@ -c wgenc.c

mp716-cloud-agent: main.c tcp_client.c persist.c imei.c agent.h wgenc.h $(MP716_WGENC_OBJ)
	$(CC) $(CFLAGS) $(CPPFLAGS) -o $@ main.c tcp_client.c persist.c imei.c $(MP716_WGENC_OBJ) $(LDFLAGS) $(LDLIBS)
clean:
	rm -f mp716-cloud-agent $(MP716_WGENC_OBJ)
.PHONY: all clean
