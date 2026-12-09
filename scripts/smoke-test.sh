#!/usr/bin/env bash
set -euo pipefail

image=${1:?Usage: bash scripts/smoke-test.sh IMAGE}
container=
moodle_volume=
data_volume=
cleanup() {
    local status=$?
    if [[ -n "$container" ]]; then
        if (( status != 0 )); then
            docker logs "$container" >&2 || true
        fi
        docker rm -f "$container" >/dev/null || true
    fi
    if [[ -n "$moodle_volume" ]]; then
        docker volume rm "$moodle_volume" >/dev/null || true
    fi
    if [[ -n "$data_volume" ]]; then
        docker volume rm "$data_volume" >/dev/null || true
    fi
}
trap cleanup EXIT

[[ $(docker image inspect --format '{{.Os}}/{{.Architecture}} {{.Config.User}}' "$image") == 'linux/amd64 1001:0' ]]

moodle_volume=$(docker volume create)
data_volume=$(docker volume create)
moodle_mount=(--mount "type=volume,source=$moodle_volume,target=/bitnami/moodle")
data_mount=(--mount "type=volume,source=$data_volume,target=/bitnami/moodledata,volume-nocopy")

# Populate the temporary volume and prepare the PHP endpoint.
docker run --rm --user 0:0 "${moodle_mount[@]}" "${data_mount[@]}" \
    --entrypoint /bin/sh "$image" -ec '
        printf "%s\n" "<?php // Smoke-test placeholder. No database configured." > /bitnami/moodle/config.php
        cat > /bitnami/moodle/container-smoke-test.php <<PHP_TEST
<?php
header("Content-Type: application/json");

\$file = tempnam("/bitnami/moodledata", "smoke-");
if (\$file === false || dirname(\$file) !== "/bitnami/moodledata" ||
    file_put_contents(\$file, "moodle") !== 6 || !unlink(\$file)) {
    http_response_code(500);
    exit("Moodle data volume is not writable");
}

\$extensions = ["imap", "sodium", "tidy"];
echo json_encode([
    "uid" => posix_geteuid(),
    "php" => PHP_VERSION,
    "sapi" => PHP_SAPI,
    "https" => (\$_SERVER["HTTPS"] ?? "") === "on",
    "extensions" => array_combine(\$extensions, array_map("extension_loaded", \$extensions)),
]);
PHP_TEST
        chown 1001:0 /bitnami/moodledata
    '

# Keep the bundled Moodle 3.10.4 startup check covered as well.
container=$(docker create --user 1001:0 "${moodle_mount[@]}" "${data_mount[@]}" \
    --entrypoint /opt/bitnami/scripts/moodle/entrypoint.sh "$image" /opt/bitnami/scripts/moodle/run.sh)
docker start "$container" >/dev/null
sleep 1
if [[ $(docker inspect --format '{{.State.Running}}' "$container") != true ]]; then
    echo "Bundled Moodle 3.10.4 fixture failed to start." >&2
    exit 1
fi
docker rm -f "$container" >/dev/null
container=

# Replace the bundled version.php with the production Moodle 3.10.9 fixture.
docker run --rm --user 0:0 "${moodle_mount[@]}" --entrypoint /bin/sh "$image" -ec '
    cat > /bitnami/moodle/version.php <<PHP_VERSION
<?php
\$release = "3.10.9 (Build: 20220117)";
\$version = 2020110909.00;
PHP_VERSION
'

container=$(docker create --user 1001:0 "${moodle_mount[@]}" "${data_mount[@]}" \
    --env APACHE_PUBLIC_SERVER_NAME=https://teach.dariah.eu:443 \
    -p 127.0.0.1::8080 -p 127.0.0.1::8443 \
    --entrypoint /opt/bitnami/scripts/moodle/entrypoint.sh "$image" /opt/bitnami/scripts/moodle/run.sh)
docker start "$container" >/dev/null
http=$(docker port "$container" 8080/tcp)
https=$(docker port "$container" 8443/tcp)

for scheme in http https; do
    address=$http
    tls_options=()
    if [[ "$scheme" == https ]]; then
        address=$https
        tls_options=(--insecure) # The entrypoint generates a self-signed certificate.
    fi
    if ! response=$(curl --fail --silent --retry 30 --retry-delay 1 --retry-connrefused \
        --retry-all-errors --max-time 5 "${tls_options[@]}" \
        "$scheme://$address/container-smoke-test.php"); then
        echo "Smoke-test request failed over $scheme." >&2
        exit 1
    fi
    printf '%s %s\n' "$scheme" "$response"
    jq -r '"Optional extensions: " + ([.extensions | to_entries[] | "\(.key)=\(.value)"] | join(", "))' \
        <<<"$response"
    jq -e --arg scheme "$scheme" \
        '.uid == 1001 and (.php | startswith("7.4.")) and .sapi == "apache2handler"
        and .https == ($scheme == "https")
        and (.extensions.imap | type == "boolean")
        and (.extensions.sodium | type == "boolean")
        and (.extensions.tidy | type == "boolean")' <<<"$response" >/dev/null
done

redirect_response=$(curl --silent --show-error --max-time 5 \
    --header 'Host: teach.dariah.eu' --header 'X-Forwarded-Proto: https' \
    --dump-header - --output /dev/null "http://$http/login")
redirect_status=$(sed -n '1s/^[^ ]* \([0-9][0-9][0-9]\).*/\1/p' <<<"$redirect_response")
redirect_location=$(sed -n 's/^[Ll]ocation: //p' <<<"$redirect_response" | tr -d '\r')
if [[ "$redirect_status" != 301 || "$redirect_location" != https://teach.dariah.eu/login/ ]]; then
    printf 'Unexpected /login redirect: HTTP %s, Location: %s\n' \
        "${redirect_status:-unknown}" "${redirect_location:-missing}" >&2
    exit 1
fi
printf 'HTTP backend /login redirect: %s %s\n' "$redirect_status" "$redirect_location"

docker rm -f "$container" >/dev/null
container=

docker run --rm --user 0:0 "${moodle_mount[@]}" --entrypoint /bin/sh "$image" -ec '
    cat > /bitnami/moodle/version.php <<PHP_VERSION
<?php
\$release = "3.10.5 (Build: 20220117)";
\$version = 2020110905.00;
PHP_VERSION
'
if output=$(docker run --rm --user 1001:0 "${moodle_mount[@]}" "${data_mount[@]}" "$image" 2>&1); then
    echo "Unsupported Moodle PVC version unexpectedly started." >&2
    exit 1
fi
printf '%s\n' "$output"
grep -Fq 'Detected release: 3.10.5 (Build: 20220117)' <<<"$output"
grep -Fq 'Detected version: 2020110905.00' <<<"$output"
grep -Fq 'Accepted versions: Moodle 3.10.4 (2020110904.00), Moodle 3.10.9 (2020110909.00).' <<<"$output"
echo 'Rejected unsupported Moodle 3.10.5 PVC fixture.'
