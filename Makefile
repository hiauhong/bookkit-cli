# bookkit-cli — 构建入口
#
# 产物是**单个自包含二进制** .build/release/bookkit。
# 这不是为了好看——「完全磁盘访问」要授权的是**一个具体文件**，
# 二进制越小越自包含，授权和分发就越不容易出错。

BIN     = .build/release/bookkit
PREFIX ?= /usr/local

.PHONY: all build test doctor smoke install clean

all: build

build:
	swift build -c release
	@printf '  产物 %s\n' "$(BIN)"

test:
	swift test

## 对真实 Apple Books 数据跑一次诊断（需要完全磁盘访问权限）
doctor: build
	@$(BIN) doctor

## 端到端冒烟：用合成库跑通 doctor → dump（不需要完全磁盘访问权限）
smoke: build
	@Scripts/smoke-test.sh

install: build
	@mkdir -p "$(PREFIX)/bin"
	@cp "$(BIN)" "$(PREFIX)/bin/bookkit"
	@printf '  已安装到 %s/bin/bookkit\n' "$(PREFIX)"

clean:
	swift package clean
	rm -rf .build
