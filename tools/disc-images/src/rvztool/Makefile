CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra -std=c11 -D_POSIX_C_SOURCE=200809L -D_DEFAULT_SOURCE
CFLAGS += -Wno-deprecated-declarations
LDLIBS := -lzstd -llzma -lcrypto -lz -pthread

SRCS := main.c rvz.c lfg.c wii.c
OBJS := $(SRCS:.c=.o)
BIN := ../../bin/rvztool

.PHONY: all clean
all: $(BIN)

$(BIN): $(OBJS)
	@mkdir -p $(dir $(BIN))
	$(CC) $(CFLAGS) -o $@ $(OBJS) $(LDLIBS)

%.o: %.c common.h
	$(CC) $(CFLAGS) -c -o $@ $<

clean:
	rm -f $(OBJS) $(BIN)
