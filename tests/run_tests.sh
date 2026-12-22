#!/bin/bash
# 养成引擎测试（纯 C，Linux/macOS 均可）
set -e
cd "$(dirname "$0")/.."
cc -std=c99 -Wall -Wextra -Werror -I. tests/test_engine.c LCPetEngine.c -lm -o /tmp/lcpet_test_engine
/tmp/lcpet_test_engine
