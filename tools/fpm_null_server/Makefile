CC ?= gcc
CFLAGS ?= -O3 -std=gnu11 -Wall -Wextra -Werror -pthread
LDFLAGS ?=
ROOT_DIR ?= $(abspath $(CURDIR)/../..)
OUT_DIR ?= $(ROOT_DIR)/bin
TARGET ?= $(OUT_DIR)/fpm-null-server
TARGET_STATIC ?= $(OUT_DIR)/fpm-null-server-static
SRC := $(CURDIR)/fpm_null_server.c

.PHONY: all build build-static clean

all: build

build:
	mkdir -p $(OUT_DIR)
	$(CC) $(CFLAGS) $(SRC) -o $(TARGET) $(LDFLAGS)

build-static:
	mkdir -p $(OUT_DIR)
	$(CC) $(CFLAGS) -static $(SRC) -o $(TARGET_STATIC) $(LDFLAGS)

clean:
	rm -f $(TARGET) $(TARGET_STATIC)
