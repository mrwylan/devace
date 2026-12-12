# syntax=docker/dockerfile:1.7
# ADR-007 (NFR-013, NFR-014, NFR-015, NFR-008, C-009):
# Multi-platform (linux/amd64, linux/arm64) minimal Java 25 Spring Boot + Vaadin 25 production image
# built exclusively from commercially unrestricted open-source components (GPLv2+CE / MIT / Apache-2.0).

# -----------------------------------------------------------------------------
# Stage 1: Compile the Spring Boot + Vaadin production fat JAR once on BUILDPLATFORM
# -----------------------------------------------------------------------------
FROM --platform=$BUILDPLATFORM eclipse-temurin:25-jdk-alpine AS builder

WORKDIR /workspace

# Vaadin 25 -Pproduction frontend bundling (Vite/npm) requires musl-native Node.js on Alpine (C-009: MIT).
RUN apk add --no-cache nodejs npm

COPY .mvn .mvn
COPY mvnw pom.xml ./
RUN sed -i 's/\r$//' mvnw && chmod +x mvnw

COPY src src

# -Pproduction bundles the Vaadin frontend; without it the container fails at startup in dev mode.
RUN --mount=type=cache,target=/root/.m2 \
    ./mvnw -B -Pproduction package -DskipTests \
    && cp target/devace-*.jar /workspace/app.jar

# -----------------------------------------------------------------------------
# Stage 2: Derive minimal custom Java 25 JRE for TARGETPLATFORM via jdeps + jlink
# -----------------------------------------------------------------------------
FROM eclipse-temurin:25-jdk-alpine AS jre-builder

COPY --from=builder /workspace/app.jar /tmp/app.jar

RUN set -eux; \
    apk add --no-cache zip; \
    mkdir -p /tmp/unpacked; \
    cd /tmp/unpacked; \
    jar xf /tmp/app.jar; \
    # Strip module-info.class from temporary lib copies so jdeps scans all classes in classpath mode
    # without aborting on optional/excluded module descriptors (e.g. swagger-annotations excluded in pom.xml).
    for jar_file in /tmp/unpacked/BOOT-INF/lib/*.jar; do \
        zip -qd "${jar_file}" 'module-info.class' 'META-INF/versions/*/module-info.class' 2>/dev/null || true; \
    done; \
    JDEPS_MODULES="$(jdeps \
        --ignore-missing-deps \
        -q \
        --recursive \
        --multi-release 25 \
        --print-module-deps \
        --class-path '/tmp/unpacked/BOOT-INF/lib/*' \
        /tmp/unpacked/BOOT-INF/classes /tmp/unpacked/BOOT-INF/lib/*.jar)"; \
    # jdk.crypto.ec is required at runtime for HTTPS (OpenRouter) and SMTP STARTTLS.
    MODULES="${JDEPS_MODULES},jdk.crypto.ec"; \
    echo "Resolved jlink modules: ${MODULES}"; \
    jlink \
        --add-modules "${MODULES}" \
        --strip-debug \
        --no-man-pages \
        --no-header-files \
        --compress=zip-6 \
        --output /opt/java-minimal; \
    rm -rf /tmp/unpacked /tmp/app.jar

# -----------------------------------------------------------------------------
# Stage 3: Minimal non-root Alpine 3.21 runtime image (NFR-014, NFR-015, C-009)
# -----------------------------------------------------------------------------
FROM alpine:3.21 AS runtime

LABEL org.opencontainers.image.title="devace" \
      org.opencontainers.image.description="KI-gestütztes Kompetenz-Assessment für Entwicklungsteams" \
      org.opencontainers.image.licenses="MIT"

# NFR-015: Run exclusively as an unprivileged user (non-root).
RUN addgroup -S devace \
    && adduser -S -G devace -h /app -s /sbin/nologin devace

WORKDIR /app

COPY --from=jre-builder /opt/java-minimal /opt/java
COPY --from=builder --chown=devace:devace /workspace/app.jar /app/app.jar

ENV JAVA_HOME=/opt/java \
    PATH="/opt/java/bin:${PATH}" \
    # NFR-014 / NFR-008: Compact default heap, overridable via JAVA_OPTS when load requires more memory.
    JAVA_OPTS="-XX:+UseSerialGC -Xms32m -Xmx192m" \
    SERVER_PORT=8080

USER devace

EXPOSE 8080

ENTRYPOINT ["sh", "-c", "exec java ${JAVA_OPTS} -jar /app/app.jar \"$@\"", "--"]
