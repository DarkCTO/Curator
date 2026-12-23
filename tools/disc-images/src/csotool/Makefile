CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra -std=c11 -D_POSIX_C_SOURCE=200809L -D_FILE_OFFSET_BITS=64
CFLAGS += -Wno-deprecated-declarations
LDLIBS := -lcrypto -lz -llz4 -pthread

BIN := ../../bin/csotool

.PHONY: all clean
all: $(BIN)

$(BIN): main.c
	@mkdir -p $(dir $(BIN))
	$(CC) $(CFLAGS) -o $@ main.c $(LDLIBS)

clean:
	rm -f $(BIN)
