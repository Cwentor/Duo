#!/usr/bin/env bash
# Maven 调用的「远端仓库瞬时故障」重试封装（CI 稳定性）
#
# 用法：
#   bash .github/scripts/mvn-retry.sh <mvnw 参数...>
#   例：bash .github/scripts/mvn-retry.sh -B -Dduo.docker.enabled=false test
#
# 为什么需要（立案：2026-12-01 nightly 红，run 46604135532）：
#   regression 档 **355 个测试全绿**（fail=0 error=0），构建却红了——唯一原因是解析
#   `maven-jar-plugin:3.5.1` 的 POM 时中央仓库返回 **HTTP 429（限流）**。
#   GitHub 托管 runner 的出口 IP 与他厂共享，429/5xx 属于**环境噪声**而非代码问题；
#   但一次瞬时噪声就让整轮 nightly 变红，"红 = 代码坏了"的语义因此失真。
#
# 设计取舍（关键：只重试**可归因于远端仓库/传输层**的失败）：
#   - 测试断言失败、编译错误、超时**不含**下列特征串 ⇒ 不重试，绝不掩盖真实失败；
#   - 404/401/403（制品真的不存在 / 无权限）**不重试**——重试只会把一次确定性失败
#     拖成三次，白烧 2 分钟且照样红；
#   - 每次重试都打 `::warning::`，在 Actions 摘要里可见（沿用 T8「不许静默」的口径：
#     重试可以发生，但必须留痕，不能让一次限流悄悄变成"什么都没发生"）。
#
# 退出码：最后一次尝试的 Maven 退出码**原样透传**，门禁语义不变。
set -uo pipefail

ATTEMPTS="${MVN_RETRY_ATTEMPTS:-3}"
BASE_DELAY="${MVN_RETRY_DELAY:-20}"

# 可重试：限流 / 5xx / 传输中断 / 依赖解析期拿不到制品
TRANSIENT_RE='HTTP Status: 429|HTTP Status: 50[0234]|Could not transfer artifact|PluginResolutionException|Could not resolve dependencies|Connection reset|connect timed out|Read timed out|Temporary failure in name resolution|Remote host terminated the handshake|Received fatal alert|Premature end of Content-Length'
# 不可重试：客户端侧确定性错误（制品不存在 / 无权限 / 认证失败）
PERMANENT_RE='HTTP Status: 40[0134]|Could not find artifact|Non-resolvable parent POM'

log="$(mktemp)"
trap 'rm -f "$log"' EXIT

for (( attempt=1; attempt<=ATTEMPTS; attempt++ )); do
  ./mvnw "$@" 2>&1 | tee "$log"
  status=${PIPESTATUS[0]}

  if [ "$status" -eq 0 ]; then
    exit 0
  fi

  if grep -qE "$PERMANENT_RE" "$log"; then
    echo "::error::mvnw 失败（exit ${status}）：远端仓库返回确定性错误（制品缺失/无权限），重试无意义"
    exit "$status"
  fi

  if ! grep -qE "$TRANSIENT_RE" "$log"; then
    echo "::error::mvnw 失败（exit ${status}）：未命中远端仓库瞬时故障特征，判定为真实失败，不重试"
    exit "$status"
  fi

  if [ "$attempt" -ge "$ATTEMPTS" ]; then
    echo "::error::mvnw 连续 ${ATTEMPTS} 次命中远端仓库瞬时故障（最后一次 exit ${status}）——重试额度用尽"
    exit "$status"
  fi

  wait_s=$(( BASE_DELAY * attempt ))
  echo "::warning::mvnw 第 ${attempt}/${ATTEMPTS} 次失败命中远端仓库瞬时故障（如 HTTP 429 限流）；${wait_s}s 后重试"
  sleep "$wait_s"
done
