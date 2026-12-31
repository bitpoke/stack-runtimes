#!/usr/bin/env bats

# Behavior tests for supervisord and dockerize in the php-runtime image.
# Requires TEST_IMAGE. Containers are probed from the inside, so no host ports are used.

CONTAINER=""

setup() {
    [ -n "$TEST_IMAGE" ]
    CONTAINER="php-runtime-e2e-${BATS_TEST_NUMBER}-$$"
    TEST_TMP_DIR="$(mktemp -d)"
}

teardown() {
    if [ -n "$CONTAINER" ]; then
        docker logs "$CONTAINER" 2>&1 | tail -n 50 || true
        docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
    fi
    [ -d "$TEST_TMP_DIR" ] && rm -rf "$TEST_TMP_DIR"
    return 0
}

start() {
    docker run -d --name "$CONTAINER" "$@" "$TEST_IMAGE" >/dev/null
}

cexec() {
    docker exec "$CONTAINER" "$@"
}

# wait until the site answers on the given port (default: 8080)
wait_http() {
    local port="${1:-8080}"
    for _ in $(seq 1 60); do
        if cexec curl -fs -o /dev/null "http://127.0.0.1:${port}/"; then
            return 0
        fi
        sleep 1
    done
    echo "site did not become ready on port ${port}" >&2
    return 1
}

wait_for() {
    for _ in $(seq 1 60); do
        if "$@"; then
            return 0
        fi
        sleep 1
    done
    return 1
}

statuses() {
    cexec supervisord ctl -s http://127.0.0.1:9001 status
}

@test "supervisord starts nginx and php-fpm and the site is served" {
    start
    wait_http
    [ "$(cexec curl -fs http://127.0.0.1:8080/ | grep -c 'PHP Version')" -ge 1 ]
}

@test "supervisord reports nginx and php-fpm as running" {
    start
    wait_http
    run statuses
    echo "$output"
    [ "$status" -eq 0 ]
    echo "$output" | grep -Ei "nginx +running"
    echo "$output" | grep -Ei "php-fpm +running"
}

@test "supervisord restarts a program that exits" {
    start
    wait_http
    local old_pid
    old_pid="$(cexec pgrep -o -x php-fpm)"
    cexec kill -TERM "$old_pid"
    wait_for sh -c "[ \"\$(docker exec $CONTAINER pgrep -o -x php-fpm)\" ] && [ \"\$(docker exec $CONTAINER pgrep -o -x php-fpm)\" != \"$old_pid\" ]"
    wait_http
}

@test "supervisord starts programs from supervisor.d" {
    chmod 755 "$TEST_TMP_DIR"
    cat > "$TEST_TMP_DIR/marker.conf" <<'EOF'
[program:marker]
command = /bin/sh -c "echo started > /tmp/marker && sleep 3600"
autorestart = false
EOF
    chmod 644 "$TEST_TMP_DIR/marker.conf"
    start -v "$TEST_TMP_DIR/marker.conf:/usr/local/docker/etc/supervisor.d/marker.conf:ro"
    wait_http
    wait_for docker exec "$CONTAINER" test -f /tmp/marker
    run statuses
    echo "$output"
    echo "$output" | grep -Ei "marker +running"
}

@test "supervisord stops nginx before php-fpm on SIGTERM" {
    start
    wait_http
    docker stop -t 30 "$CONTAINER" >/dev/null
    local logs
    logs="$(docker logs "$CONTAINER" 2>&1)"
    echo "$logs"
    local nginx_line fpm_line
    nginx_line="$(echo "$logs" | grep -n "\[start-nginx\] Stopped nginx" | head -n1 | cut -d: -f1)"
    fpm_line="$(echo "$logs" | grep -n "\[start-php-fpm\] Stopped php-fpm" | head -n1 | cut -d: -f1)"
    [ -n "$nginx_line" ]
    [ -n "$fpm_line" ]
    [ "$nginx_line" -lt "$fpm_line" ]
    # 137 means docker had to SIGKILL the container after the timeout
    [ "$(docker inspect -f '{{.State.ExitCode}}' "$CONTAINER")" -ne 137 ]
}

@test "supervisord reaps orphaned processes as PID 1" {
    start
    wait_http
    cexec sh -c 'sleep 1 & exit 0'
    sleep 4
    [ "$(cexec ps -eo stat= | grep -c '^Z' || true)" -eq 0 ]
}

@test "dockerize renders the PORT variable into the nginx config" {
    start -e PORT=8123
    wait_http 8123
    cexec grep -q "listen *8123 default_server" /usr/local/docker/etc/nginx/conf.d/99-default-server.conf
}

@test "dockerize renders STACK_METRICS_PORT into the metrics server" {
    start -e STACK_METRICS_PORT=9246
    wait_http
    cexec grep -q "listen 9246;" /usr/local/docker/etc/nginx/conf.d/90-metrics.conf
    [ "$(cexec curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:9246/metrics/nginx)" -eq 200 ]
}

@test "dockerize selects the debug binary for NGINX_ERROR_LOG_LEVEL=debug" {
    start -e NGINX_ERROR_LOG_LEVEL=debug
    wait_http
    cexec grep -q "/usr/bin/openresty-debug " /usr/local/docker/etc/start-nginx.sh
    run cexec grep -q "/usr/bin/openresty -p" /usr/local/docker/etc/start-nginx.sh
    [ "$status" -ne 0 ]
}

@test "dockerize uses the regular binary by default" {
    start
    wait_http
    cexec grep -q "/usr/bin/openresty -p" /usr/local/docker/etc/start-nginx.sh
    run cexec grep -q "openresty-debug" /usr/local/docker/etc/start-nginx.sh
    [ "$status" -ne 0 ]
}

@test "dockerize does not overwrite existing files with -no-overwrite" {
    run docker run --rm "$TEST_IMAGE" sh -c \
        'echo custom > /usr/local/docker/etc/php.ini && /usr/local/docker/bin/docker-entrypoint cat /usr/local/docker/etc/php.ini'
    echo "$output"
    [ "$status" -eq 0 ]
    [ "$output" = "custom" ]
}

@test "dockerize -wait fails after the timeout" {
    run docker run --rm "$TEST_IMAGE" dockerize -wait tcp://127.0.0.1:1 -timeout 1s
    echo "$output"
    [ "$status" -ne 0 ]
}

@test "dockerize -wait succeeds when the target is reachable" {
    start
    wait_http
    cexec dockerize -wait tcp://127.0.0.1:8080 -timeout 5s
}
