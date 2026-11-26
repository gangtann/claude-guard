#!/bin/bash
# 运行 Tests/ 里的小测试（把要测的源文件和测试一起编译）
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/test
cp Tests/NetTests.swift .build/test/main.swift
swiftc -swift-version 5 -module-name GuardTests Sources/ClaudeGuard/Net.swift Sources/ClaudeGuard/Config.swift .build/test/main.swift -o .build/test/run
.build/test/run
