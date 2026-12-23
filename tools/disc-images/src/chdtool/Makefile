CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra -std=c11 -D_POSIX_C_SOURCE=200809L -D_FILE_OFFSET_BITS=64
LDLIBS := -lz -llzma -lzstd -lFLAC -lcrypto -pthread

SRCS := main.c util.c huffman.c ecc.c codec.c cue.c
OBJS := $(SRCS:.c=.o)
BIN := ../../bin/chdtool

.PHONY: all clean
all: $(BIN)

$(BIN): $(OBJS)
	@mkdir -p $(dir $(BIN))
	$(CC) $(CFLAGS) -o $@ $(OBJS) $(LDLIBS)

%.o: %.c chd.h
	$(CC) $(CFLAGS) -c -o $@ $<

clean:
	rm -f $(OBJS) $(BIN)
