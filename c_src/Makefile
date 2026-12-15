ERL_INCLUDE := $(shell erl -noshell -eval 'io:format("~s/usr/include", [code:root_dir()]), halt().')
UNAME_S := $(shell uname -s)

CC ?= cc
CFLAGS := -O3 -std=c99 -Wall -Wextra -Werror -fPIC -I"$(ERL_INCLUDE)"

ifeq ($(UNAME_S),Darwin)
    LDFLAGS := -shared -undefined dynamic_lookup
else
    LDFLAGS := -shared
endif

TARGET := ../priv/wg_noise_nif.so

all: $(TARGET)

$(TARGET): wg_noise_nif.c
	@mkdir -p ../priv
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $< -lm

clean:
	rm -f $(TARGET)

.PHONY: all clean
