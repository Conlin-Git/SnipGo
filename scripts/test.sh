#!/bin/bash
# 跑完整测试，约两分钟。发版脚本打包前会先跑它，有一个用例没过就停下。
# 用法：scripts/test.sh [测试类名...]   不带参数跑全部
#
# 各进程共用同一份偏好，会改偏好的测试类必须待在同一个进程里。真正采集屏幕的用例和别的进程同时跑时，
# 系统接口可能一直不返回，连带导出也停住，所以放到最后单独跑。每组限时，卡住会报出停在哪个用例。
# 新加的测试类不用登记：会自动归组，最后还会核对执行数量，漏跑也算失败。
set -euo pipefail
cd "$(dirname "$0")/.."

if ! built="$(swift build --build-tests 2>&1)"; then
    grep -E "error:" <<< "$built" | sort -u | head -20 >&2
    echo "编译失败" >&2
    exit 1
fi
products="$(swift build --show-bin-path)"
limit=240   # 每组最多几秒，平时最慢的一组约一分钟
logs="$(mktemp -d "${TMPDIR:-/tmp}/snipgo-tests.XXXXXXXX")"
failed=0

classes() { grep -hoE '^(@MainActor )?(final )?class [A-Za-z0-9_]+: *XCTestCase' "$@" | sed -E 's/.*class ([A-Za-z0-9_]+):.*/\1/' | sort -u; }
joined() { paste -sd, -; }
without() { grep -vxE "$1" || true; }

run() {   # 组名 测试包 类名列表
    [[ -n "$3" ]] || return 0
    if ! perl -e 'alarm shift; exec @ARGV' "$limit" xcrun xctest -XCTest "$3" "$products/$2.xctest" > "$logs/$1.log" 2>&1; then echo "$1" >> "$logs/failed"; fi
}

report() {
    local executed skipped
    executed=$(cat "$logs"/*.log | grep -cE "^Test Case .* (passed|failed|skipped) \(" || true)
    skipped=$(cat "$logs"/*.log | grep -cE "^Test Case .* skipped \(" || true)
    if [[ -f "$logs/failed" ]]; then
        failed=1
        echo "未通过的分组：$(joined < "$logs/failed")" >&2
        grep -hE "error: |Fatal error" "$logs"/*.log | cut -c1-400 | head -40 >&2 || true
        while read -r group; do
            tail -n 1 "$logs/$group.log" | grep -E "started\.$" | sed "s/^/[$group] 超时或崩溃，停在：/" >&2 || true
        done < "$logs/failed"
        echo "完整日志：$logs" >&2
    fi
    if [[ -n "${1:-}" && "$executed" -ne "$1" ]]; then
        failed=1
        echo "应有 $1 个用例，只执行了 $executed 个。日志：$logs" >&2
    fi
    if [[ $failed == 0 ]]; then
        rm -rf "$logs"
        echo "测试全部通过：$executed 个（跳过 $skipped 个）"
    fi
    exit $failed
}

core="$(classes Tests/SnipCoreTests/*.swift)"
app="$(classes Tests/SnipGoTests/*.swift)"

if [[ $# -gt 0 ]]; then
    wanted="$(printf '%s\n' "$@" | sort -u)"
    unknown="$(comm -23 <(echo "$wanted") <(printf '%s\n%s\n' "$core" "$app" | sort -u))"
    [[ -z "$unknown" ]] || { echo "没有这些测试类：$unknown" >&2; exit 2; }
    run core SnipCoreTests "$(comm -12 <(echo "$wanted") <(echo "$core") | joined)" &
    run app SnipGoTests "$(comm -12 <(echo "$wanted") <(echo "$app") | joined)" &
    wait
    report
fi

# 采集屏幕的，和用后台优先级识字、机器忙时分不到时间的
last="$( { classes $(grep -lE 'SCShareableContent|SCScreenshotManager' Tests/SnipGoTests/*.swift); echo DailyUseTests; echo OutputFixTests; } | sort -u | paste -sd'|' -)"
settings="$(classes $(grep -lE 'AppSettings|UserDefaults' Tests/SnipGoTests/*.swift) | without "$last")"
others="$(comm -23 <(echo "$app") <(echo "$settings") | without "$last")"
heavy='ScrollGradientTests|ScrollStitcherTests'

run core-gradient SnipCoreTests ScrollGradientTests &
run core-stitcher SnipCoreTests ScrollStitcherTests &
run core-rest SnipCoreTests "$(echo "$core" | without "$heavy" | joined)" &
run settings SnipGoTests "$(echo "$settings" | joined)" &
run layers SnipGoTests RecordingLayersTests &
run others SnipGoTests "$(echo "$others" | without RecordingLayersTests | joined)" &
wait
run last SnipGoTests "$(echo "$last" | tr '|' ',')"

report "$(cat Tests/*/*.swift | grep -cE '^[^/]*func test[A-Za-z0-9_]*\(')"
