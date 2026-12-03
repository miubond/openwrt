CC ?= cc
CFLAGS ?= -Os
CFLAGS += -std=c99 -Wall -Wextra -Werror
all: mp716-cloud-agent
mp716-cloud-agent: main.c tcp_client.c persist.c imei.c agent.h
	$(CC) $(CFLAGS) $(CPPFLAGS) -o $@ main.c tcp_client.c persist.c imei.c $(LDFLAGS) $(LDLIBS)
clean:
	rm -f mp716-cloud-agent
.PHONY: all clean
