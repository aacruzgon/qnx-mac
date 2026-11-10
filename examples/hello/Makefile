# Builds hello for QNX 8.0 aarch64le with the native drivers. Either put them on PATH first
# (eval "$(qnx-mac env)") or let this Makefile find them in the repository.
QNX_MAC_BIN ?= $(abspath ../../bin)
CXX := $(QNX_MAC_BIN)/qnx-clang++
CXXFLAGS ?= -std=c++17 -O2 -Wall -Wextra

hello: hello.cpp
	$(CXX) $(CXXFLAGS) $< -o $@

clean:
	rm -f hello

.PHONY: clean
