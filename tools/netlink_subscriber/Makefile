CC ?= gcc
CFLAGS ?= -O3 -std=gnu11 -Wall -Wextra -Werror
LDFLAGS ?=
ROOT_DIR ?= $(abspath $(CURDIR)/../..)
OUT_DIR ?= $(ROOT_DIR)/bin
TARGET ?= $(OUT_DIR)/netlink-subscriber
SRC := $(CURDIR)/netlink_subscriber.c

.PHONY: all build clean

all: build

build:
	mkdir -p $(OUT_DIR)
	$(CC) $(CFLAGS) $(SRC) -o $(TARGET) $(LDFLAGS)

clean:
	rm -f $(TARGET)
