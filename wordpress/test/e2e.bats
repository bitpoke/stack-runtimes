#!/usr/bin/env bats

NOW="$(date +%s)"
TEST_PORT="8080"
TEST_TMP_DIR=""
: "${TEST_HOSTNAME:=localhost}"

docker-compose() {
    cd "$TEST_TMP_DIR" && docker compose "$@"
}

wp() {
    docker-compose exec -T wordpress wp "$@"
}

install-wordpress() {
    wp core install \
            --url=http://${TEST_HOSTNAME}:${TEST_PORT} \
            --title="Test: ${BATS_TEST_NAME}" \
            --admin_user=admin \
            --admin_email=admin@example.com \
            --admin_password=not-secure
    wp option update siteurl "http://${TEST_HOSTNAME}:${TEST_PORT}/wp"
}

request() {
    local url="$1"
    echo ">>> Request: ${url}"
    read http_status_code http_redirect_url <<< "$(curl -sv -o /dev/stderr -w "%{http_code} %{redirect_url}" "${url}")"
    echo ">>> Response Code: ${http_status_code}"
    echo ">>> Redirect URL: ${http_redirect_url}"
}

setup() {
    [ -n "$TEST_IMAGE" ]
    TEST_TMP_DIR=$(mktemp -d)
    cp "$BATS_TEST_DIRNAME/docker-compose.yml" "$TEST_TMP_DIR"
    TEST_PORT="$((30000 + RANDOM % 1000))"
    export TEST_PORT
    export TEST_HOSTNAME
    docker-compose up -d
    docker-compose exec -T wordpress dockerize -wait tcp://mysql:3306 -timeout 30s
    http_status_code=0
    http_redirect_url=""
}

teardown() {
    docker-compose logs --no-color wordpress
    docker-compose rm -fs
    [ -d "$TEST_TMP_DIR" ] && rm -rf "$TEST_TMP_DIR"
}

@test "serves WordPress on the chosen PORT" {
    install-wordpress
    local url="http://${TEST_HOSTNAME}:${TEST_PORT}"
    request "$url"
    [ "$http_status_code" -eq 200 ]
    [ -z "$http_redirect_url" ]
}

@test "WordPress is installed as subdirectory" {
    install-wordpress
    local url="http://${TEST_HOSTNAME}:${TEST_PORT}/wp-admin/"
    request "$url"
    [ "$http_status_code" -eq 302 ]
    [ "$http_redirect_url" == "http://${TEST_HOSTNAME}:${TEST_PORT}/wp/wp-admin/" ]
}

@test "media proxy only allows read requests" {
    docker-compose exec -T wordpress dockerize -wait "tcp://localhost:${TEST_PORT}" -timeout 30s
    local media_path
    media_path="$(docker-compose exec -T wordpress printenv STACK_MEDIA_PATH | tr -d '\r')"
    [ -n "$media_path" ]
    local url="http://${TEST_HOSTNAME}:${TEST_PORT}${media_path}/e2e-test.txt"
    for method in PUT DELETE POST; do
        echo ">>> Request: ${method} ${url}"
        http_status_code="$(curl -s -o /dev/null -w "%{http_code}" -X "$method" --data "test" "$url")"
        echo ">>> Response Code: ${http_status_code}"
        [ "$http_status_code" -eq 404 ]
    done
}

overlay-exec() {
    docker-compose exec -T wordpress sh -c "$1"
}

setup-overlay() {
    install-wordpress
    docker-compose exec -T wordpress dockerize -wait "tcp://localhost:${TEST_PORT}" -timeout 30s
    OVERLAY_DIR="$(docker-compose exec -T wordpress printenv STACK_WEBROOT_OVERLAY_DIR | tr -d '\r')"
    DOCUMENT_ROOT="$(docker-compose exec -T wordpress printenv DOCUMENT_ROOT | tr -d '\r')"
    OVERLAY_URI="${OVERLAY_DIR#"$DOCUMENT_ROOT"}"
    [ -n "$OVERLAY_DIR" ]
    overlay-exec "mkdir -p '$OVERLAY_DIR/dir' '$OVERLAY_DIR/phpdir'"
}

body() {
    curl -s "$1"
}

@test "webroot overlay files are served from the site root" {
    setup-overlay
    overlay-exec "echo overlay-robots > '$OVERLAY_DIR/overlay.txt'"
    overlay-exec "echo overlay-index > '$OVERLAY_DIR/dir/index.html'"
    local base="http://${TEST_HOSTNAME}:${TEST_PORT}"
    request "$base/overlay.txt"
    [ "$http_status_code" -eq 200 ]
    [ "$(body "$base/overlay.txt")" = "overlay-robots" ]
    request "$base/dir/"
    [ "$http_status_code" -eq 200 ]
    [ "$(body "$base/dir/")" = "overlay-index" ]
}

@test "webroot overlay is not directly accessible" {
    setup-overlay
    overlay-exec "echo overlay-robots > '$OVERLAY_DIR/overlay.txt'"
    local base="http://${TEST_HOSTNAME}:${TEST_PORT}"
    request "$base$OVERLAY_URI/overlay.txt"
    [ "$http_status_code" -eq 404 ]
    request "$base$OVERLAY_URI/"
    [ "$http_status_code" -eq 404 ]
    request "$base$OVERLAY_URI"
    [ "$http_status_code" -eq 404 ]
}

@test "files in the site root take priority over the webroot overlay" {
    setup-overlay
    overlay-exec "echo overlay > '$OVERLAY_DIR/priority.txt'; echo docroot > '$DOCUMENT_ROOT/priority.txt'"
    local base="http://${TEST_HOSTNAME}:${TEST_PORT}"
    [ "$(body "$base/priority.txt")" = "docroot" ]
}

@test "php files in the webroot overlay are not served" {
    setup-overlay
    overlay-exec "echo '<?php echo \"executed\";' > '$OVERLAY_DIR/e2e.php'; cp '$OVERLAY_DIR/e2e.php' '$OVERLAY_DIR/phpdir/index.php'"
    local base="http://${TEST_HOSTNAME}:${TEST_PORT}"
    for path in /e2e.php /phpdir/ /phpdir/index.php "$OVERLAY_URI/e2e.php"; do
        request "$base$path"
        [ "$http_status_code" -ne 200 ] || ! body "$base$path" | grep -q "executed"
        ! body "$base$path" | grep -q "<?php"
    done
}

@test "webroot overlay serves .well-known but no other dot paths" {
    setup-overlay
    overlay-exec "mkdir -p '$OVERLAY_DIR/.well-known' && echo overlay-wk > '$OVERLAY_DIR/.well-known/e2e.txt' && echo hidden > '$OVERLAY_DIR/.hidden.txt'"
    overlay-exec "echo '<?php echo \"executed\";' > '$OVERLAY_DIR/.well-known/e2e.php'"
    local base="http://${TEST_HOSTNAME}:${TEST_PORT}"
    request "$base/.well-known/e2e.txt"
    [ "$http_status_code" -eq 200 ]
    [ "$(body "$base/.well-known/e2e.txt")" = "overlay-wk" ]
    request "$base/.hidden.txt"
    [ "$http_status_code" -eq 403 ]
    request "$base$OVERLAY_URI/.well-known/e2e.txt"
    [ "$http_status_code" -eq 404 ]
    ! body "$base/.well-known/e2e.php" | grep -qE "executed|<\?php"
}
