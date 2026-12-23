CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra -std=c11 -D_POSIX_C_SOURCE=200809L -D_DEFAULT_SOURCE -D_FILE_OFFSET_BITS=64
CFLAGS += -Wno-deprecated-declarations -I../rvztool
LDLIBS := -lcrypto -lz

BIN := ../../bin/wbfstool
SRCS := main.c ../rvztool/wii.c

.PHONY: all clean
all: $(BIN)

$(BIN): $(SRCS) ../rvztool/common.h
	@mkdir -p $(dir $(BIN))
	$(CC) $(CFLAGS) -o $@ $(SRCS) $(LDLIBS)

clean:
	rm -f $(BIN)
