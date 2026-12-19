# Duo 控制面镜像（评审 2026-10-30 交付）。三段构建：
#   ① node:22-alpine 出 console SPA（vite 直写 maven 段的 classpath 资源目录，
#      与 docs/DEVELOPMENT.md §1.4「npm build 先于 mvnw」同序，使 control jar 内嵌控制台）；
#   ② eclipse-temurin:21-jdk 跑 reactor（-DskipTests，测试归 CI regression job），
#      并把全部运行时 jar（8 模块 + 第三方）收敛到 /repo/libs；
#   ③ eclipse-temurin:21-jre 运行时（多段后镜像不含源码与构建链）。
#
# 用法：
#   docker build -t duo-sim .
#   docker run -d --name duo -p 8080:8080 -e DUO_TOKEN=<T> duo-sim
#   （或追加参数传令牌：docker run -d -p 8080:8080 duo-sim --token <T>）
#
# 安全姿态与 serve 一致（审计 C-1）：令牌必填，DUO_TOKEN 与 --token 皆缺时容器
# 拒绝启动并打印原因——镜像不提供免鉴权捷径；场景库落在 VOLUME /data。

# ---- ① 控制台 SPA ----
FROM node:22-alpine AS frontend
WORKDIR /src/console-ui
COPY console-ui/package.json console-ui/package-lock.json ./
RUN npm ci
COPY console-ui/ ./
# outDir 直指 maven 段的 duo-sim-control/target/classes/console（console-ui/vite.config.ts）
RUN npm run build

# ---- ② Maven reactor + 运行时依赖收敛 ----
# 用自带 Maven 的基础镜像直调 mvn，而非 ./mvnw：wrapper 会在容器内下载 Maven 发行包，
# 在经代理/镜像源的受限网络下 distributionSha256Sum（A6 供应链校验，宿主侧实测通过）
# 会因下载通道被改写而拒装——校验和的价值正是"宁可构建失败"，容器内因此直接用
# 基础镜像钉死的 Maven（版本由镜像 tag 保证），宿主侧 wrapper 校验不受影响。
FROM maven:3.10.2-eclipse-temurin-27 AS build
# 可选的 Maven 镜像源。中央仓库对 GitHub 托管 runner 的共享出口 IP 会持续返回 HTTP 429
# （2026-12-14 ~ 12-16 nightly supply-chain 连续红）：同一台 runner 出口 IP 在整轮构建
# 期间都被限流，打包层就地重试 3 次也救不回来。CI 构建时经 --build-arg 传入镜像地址，
# 生成 /root/.m2/settings.xml 走镜像；缺省为空，不生成，本地构建仍直连中央仓库。
# 镜像源只改写「去哪下」，坐标与校验语义不变（Maven 仍按制品校验和验证）。
ARG MAVEN_MIRROR_URL=
WORKDIR /repo
# 先拷 pom 与 wrapper：依赖不变时 Docker 层缓存直接命中
COPY pom.xml mvnw ./
COPY .mvn .mvn
RUN if [ -n "${MAVEN_MIRROR_URL}" ]; then \
        mkdir -p /root/.m2 && \
        printf '<?xml version="1.0" encoding="UTF-8"?>\n<settings>\n  <mirrors>\n    <mirror>\n      <id>ci-mirror</id>\n      <mirrorOf>central</mirrorOf>\n      <url>%s</url>\n    </mirror>\n  </mirrors>\n</settings>\n' "${MAVEN_MIRROR_URL}" > /root/.m2/settings.xml && \
        cat /root/.m2/settings.xml; \
    fi
COPY duo-sim-protocol/pom.xml duo-sim-protocol/
COPY duo-sim-kernel/pom.xml duo-sim-kernel/
COPY duo-sim-scenario/pom.xml duo-sim-scenario/
COPY duo-sim-components/pom.xml duo-sim-components/
COPY duo-sim-embedded/pom.xml duo-sim-embedded/
COPY duo-sim-junit/pom.xml duo-sim-junit/
COPY duo-sim-control/pom.xml duo-sim-control/
COPY duo-sim-examples/pom.xml duo-sim-examples/
# 预热是 best-effort（只拷 pom 时反应堆兄弟模块尚未构建，解析必然不全），故保留 `|| true`；
# 但预热失败会在 ~/.m2 留下 `*.lastUpdated` 负缓存，下一层 RUN 见到它便直接判定
# 「was not found during a previous attempt」并**拒绝重试**——一次瞬时网络故障
# （如中央仓库 429 限流）就此被伪装成「插件前缀不存在」（2026-12-01 image.yml 实测踩中，
# 报错是 `No plugin found for prefix 'dependency'`，真正原因藏在上一层的 WARNING 里）。
# 故：预热照旧容错，但把负缓存清掉，让真正必须成功的打包层还有重试机会。
RUN mvn -B -q dependency:go-offline || true
RUN find /root/.m2/repository -name '*.lastUpdated' -delete 2>/dev/null || true
COPY duo-sim-protocol duo-sim-protocol
COPY duo-sim-kernel duo-sim-kernel
COPY duo-sim-scenario duo-sim-scenario
COPY duo-sim-components duo-sim-components
COPY duo-sim-embedded duo-sim-embedded
COPY duo-sim-junit duo-sim-junit
COPY duo-sim-control duo-sim-control
COPY duo-sim-examples duo-sim-examples
# SPA 产物先进 classpath 目录再打包（maven-resources 不覆盖更新的目标文件，占位页不反冲）
COPY --from=frontend /src/duo-sim-control/target/classes/console duo-sim-control/target/classes/console
# copy-dependencies 全 reactor 汇入同一目录：examples 依赖其余全部模块，模块 jar 由此随依赖拷出。
# 但 copy-dependencies 不含 examples **自身**的 artifact——SCHEDULER/REAL 档的
# DemoSchedulerProvider 只在 examples jar 里（worker-crash-failover 模板依赖它），
# 故再把全部模块 jar 显式拷入（实测缺失时 validate 报 no implementation registered for SCHEDULER/REAL）。
# 打包层是**必须成功**的一步，故就地重试（容器内够不到 .github/scripts/mvn-retry.sh）。
# 只对远端仓库瞬时故障重试：真编译错误不含这些特征串，第一次就 fail，不会拿重试掩盖。
# 每次失败先清负缓存再退避——否则 Maven 会把「上次取不到」当成结论，重试也是空转。
RUN set -u; \
    for i in 1 2 3; do \
        if mvn -B -DskipTests package dependency:copy-dependencies -DoutputDirectory=/repo/libs > /tmp/mvn.log 2>&1; then \
            cat /tmp/mvn.log; \
            break; \
        fi; \
        cat /tmp/mvn.log; \
        if [ "$i" = 3 ] || ! grep -qE "No plugin found for prefix|was not found .* during a previous attempt|Could not transfer artifact|Could not resolve dependencies|HTTP Status: 429|HTTP Status: 50[0234]" /tmp/mvn.log; then \
            exit 1; \
        fi; \
        echo "第 ${i} 次失败命中远端仓库瞬时故障（如 429 限流）；清理负缓存后重试"; \
        find /root/.m2/repository -name '*.lastUpdated' -delete 2>/dev/null || true; \
        sleep 15; \
    done; \
    cp duo-sim-*/target/duo-sim-*.jar /repo/libs/

# ---- ③ 运行时 ----
FROM eclipse-temurin:21-jre-jammy
WORKDIR /app
COPY --from=build /repo/libs libs/
# 非 root 运行（评审 2026-10-30）：控制面是执行面（拉进程/写盘），root 会放大任何注入/校验缺陷的后果。
# /app/build 预建并授权：SUT 端点配置文件按仓库约定写 ./build（ComponentBootstrapper 相对路径），
# 非匿名 root 时缺它则 POST /scenario 直接 500（实测发现）。
RUN useradd --system --uid 10001 --shell /usr/sbin/nologin duo \
    && mkdir -p /data/library /app/build && chown -R duo:duo /data /app/build
USER duo
# 容器内监听 0.0.0.0（隔离边界＝网络命名空间，鉴权仍由 bearer token 承担；
# Host 回环守卫随绑定面联动放开，Origin 守卫与鉴权不变）；
# 场景库（fork/保存的用户场景）落 /data/library，VOLUME 支持挂卷持久化
VOLUME ["/data"]
EXPOSE 8080
ENTRYPOINT ["java", "-cp", "libs/*", "io.duo.sim.control.cli.DuoCli", "serve", \
            "--port", "8080", "--bind", "0.0.0.0", "--library-dir", "/data/library"]
