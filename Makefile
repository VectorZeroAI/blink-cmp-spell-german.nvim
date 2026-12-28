CXX ?= c++
PKG_CONFIG ?= pkg-config
LUA ?= $(shell command -v luajit || command -v lua || command -v texlua 2>/dev/null)
CXXSTD ?= -std=c++17
CXXFLAGS ?= -O3 -DNDEBUG
CPPFLAGS ?=
LDFLAGS ?=

ICU_CFLAGS ?= $(shell $(PKG_CONFIG) --cflags icu-uc 2>/dev/null)
ICU_LIBS ?= $(shell $(PKG_CONFIG) --libs icu-uc 2>/dev/null || printf '%s' '-licuuc -licudata')
NUSPELL_CFLAGS ?= $(shell $(PKG_CONFIG) --cflags nuspell 2>/dev/null)
NUSPELL_LIBS ?= $(shell $(PKG_CONFIG) --libs nuspell 2>/dev/null)
ifeq ($(strip $(NUSPELL_LIBS)),)
NUSPELL_LIBS = -lnuspell
endif

WARNINGS := -Wall -Wextra -Wpedantic -Wconversion -Wshadow
TARGET := build/blink-cmp-nuspell
MOCK_TARGET := build/blink-cmp-nuspell-mock
INDEX_TEST := build/word-index-test
PERSONAL_TEST := build/personal-dictionary-test

.PHONY: all clean install test test-index test-personal test-mock test-lua

all: $(TARGET)

$(TARGET): src/main.cpp src/word_index.cpp src/word_index.hpp src/personal_dictionary.cpp src/personal_dictionary.hpp
	@mkdir -p build
	$(CXX) $(CPPFLAGS) $(CXXSTD) $(CXXFLAGS) $(WARNINGS) $(NUSPELL_CFLAGS) $(ICU_CFLAGS) \
		src/main.cpp src/word_index.cpp src/personal_dictionary.cpp -o $@ $(LDFLAGS) $(NUSPELL_LIBS) $(ICU_LIBS)

$(INDEX_TEST): tests/word_index_test.cpp src/word_index.cpp src/word_index.hpp src/personal_dictionary.cpp src/personal_dictionary.hpp
	@mkdir -p build
	$(CXX) $(CPPFLAGS) $(CXXSTD) -O2 $(WARNINGS) $(ICU_CFLAGS) -Isrc \
		tests/word_index_test.cpp src/word_index.cpp src/personal_dictionary.cpp -o $@ $(LDFLAGS) $(ICU_LIBS)


$(PERSONAL_TEST): tests/personal_dictionary_test.cpp src/personal_dictionary.cpp src/personal_dictionary.hpp src/word_index.cpp src/word_index.hpp
	@mkdir -p build
	$(CXX) $(CPPFLAGS) $(CXXSTD) -O2 $(WARNINGS) $(ICU_CFLAGS) -Isrc \
		tests/personal_dictionary_test.cpp src/personal_dictionary.cpp src/word_index.cpp -o $@ $(LDFLAGS) $(ICU_LIBS)

$(MOCK_TARGET): src/main.cpp src/word_index.cpp src/word_index.hpp src/personal_dictionary.cpp src/personal_dictionary.hpp tests/mock_include/nuspell/dictionary.hxx tests/mock_include/nuspell/finder.hxx
	@mkdir -p build
	$(CXX) $(CPPFLAGS) $(CXXSTD) -O2 $(WARNINGS) $(ICU_CFLAGS) -Itests/mock_include -Isrc \
		src/main.cpp src/word_index.cpp src/personal_dictionary.cpp -o $@ $(LDFLAGS) $(ICU_LIBS)

test-index: $(INDEX_TEST)
	./$(INDEX_TEST)

test-personal: $(PERSONAL_TEST)
	./$(PERSONAL_TEST)

test-mock: $(MOCK_TARGET)
	./tests/mock_worker.sh

test-lua:
	@if [ -n "$(LUA)" ]; then \
		$(LUA) tests/lua_source_test.lua "$(CURDIR)"; \
	else \
		echo 'Lua runtime not found; skipping Lua source tests'; \
	fi

test: test-index test-personal test-mock test-lua

install: $(TARGET)
	install -Dm755 $(TARGET) "$(DESTDIR)$(PREFIX)/bin/blink-cmp-nuspell"

PREFIX ?= $(HOME)/.local

clean:
	rm -rf build
