# syntax=docker/dockerfile:1

# Build-time source for the bundled Moodle tree; the runtime base is pinned below.
ARG MOODLE_IMAGE=docker.io/acdhch/moodle@sha256:c06bd0aced11704edb861e629c7c60f84af1881e0a5301e6c2a31831206cf247
FROM ${MOODLE_IMAGE} AS moodle_source

FROM ghcr.io/mpyw/php-eol-cve-2026-109618-109619:7.4-apache@sha256:d28f3adc4ad5d021760d43d9976bab6139b7b5563411994ecf34c004aa2d4e64

RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        $PHPIZE_DEPS \
        libfreetype6-dev libgmp-dev libicu-dev libjpeg62-turbo-dev \
        libldap2-dev libpng-dev libpq-dev libwebp-dev libxml2-dev \
        libxslt1-dev libzip-dev; \
    docker-php-ext-configure gd --with-freetype --with-jpeg; \
    docker-php-ext-install -j"$(nproc)" \
        bcmath gd gmp intl ldap mysqli opcache pcntl pdo_mysql pgsql soap xsl zip xmlrpc; \
    apt-get purge -y $PHPIZE_DEPS \
        libfreetype6-dev libgmp-dev libicu-dev libjpeg62-turbo-dev \
        libldap2-dev libpng-dev libpq-dev libwebp-dev libxml2-dev \
        libxslt1-dev libzip-dev; \
    rm -rf /var/lib/apt/lists/*

RUN <<'PHP_CHECK'
set -eu
php -r '
if (PHP_MAJOR_VERSION !== 7 || PHP_MINOR_VERSION !== 4) {
    fwrite(STDERR, "Expected PHP 7.4, found " . PHP_VERSION . "\n");
    exit(1);
}
foreach (["bcmath", "curl", "fileinfo", "gd", "gmp", "intl", "ldap",
          "mbstring", "mysqli", "mysqlnd", "openssl", "PDO", "pdo_mysql",
          "pgsql", "pcntl", "posix", "soap", "xml", "xmlrpc", "xsl", "zip",
          "Zend OPcache"] as $extension) {
    if (!extension_loaded($extension)) {
        fwrite(STDERR, "Missing PHP extension: $extension\n");
        exit(1);
    }
}
foreach (["imap", "sodium", "tidy"] as $extension) {
    printf("Optional PHP extension %s: %s\n",
        $extension, extension_loaded($extension) ? "available" : "missing");
}
'
PHP_CHECK

# The Bitnami image is only a build-time source for the bundled code. The PVC
# mounted at runtime overrides this tree and is never modified by the entrypoint.
COPY --from=moodle_source /opt/bitnami/moodle/ /bitnami/moodle/

RUN useradd --uid 1001 --gid 0 --no-create-home --shell /usr/sbin/nologin moodle \
    && mkdir -p /bitnami/moodledata /opt/bitnami/php/bin /opt/bitnami/scripts/moodle \
    && ln -s /bitnami/moodle /opt/bitnami/moodle \
    && ln -s /usr/local/bin/php /opt/bitnami/php/bin/php \
    && ln -s /usr/local/bin/moodle-entrypoint /opt/bitnami/scripts/moodle/entrypoint.sh \
    && ln -s /usr/local/bin/moodle-entrypoint /opt/bitnami/scripts/moodle/run.sh \
    && test -f /bitnami/moodle/version.php

ENV PATH="/opt/bitnami/php/bin:${PATH}" \
    MOODLE_DATA_DIR=/bitnami/moodledata \
    APACHE_RUN_USER=moodle \
    APACHE_RUN_GROUP=root \
    APACHE_RUN_DIR=/tmp/moodle-apache/run \
    APACHE_LOCK_DIR=/tmp/moodle-apache/lock \
    APACHE_LOG_DIR=/tmp/moodle-apache/log \
    APACHE_HTTP_PORT_NUMBER=8080 \
    APACHE_HTTPS_PORT_NUMBER=8443 \
    APACHE_PUBLIC_SERVER_NAME=localhost

RUN a2enmod ssl rewrite \
    && a2dissite 000-default \
    && cat > /etc/apache2/ports.conf <<'PORTS'
Listen ${APACHE_HTTP_PORT_NUMBER}
<IfModule ssl_module>
    Listen ${APACHE_HTTPS_PORT_NUMBER}
</IfModule>
PORTS

RUN <<'APACHE'
set -eu
cat > /etc/apache2/sites-available/moodle-container.conf <<'HTTPD'
ServerName ${APACHE_PUBLIC_SERVER_NAME}
UseCanonicalName On
UseCanonicalPhysicalPort Off

<VirtualHost *:${APACHE_HTTP_PORT_NUMBER}>
    ServerName ${APACHE_PUBLIC_SERVER_NAME}
    DocumentRoot /bitnami/moodle
    DirectoryIndex index.php index.html
    ErrorLog /dev/stderr
    CustomLog /dev/stdout combined
    <Directory />
        Require all denied
    </Directory>
    <Directory /bitnami/moodle>
        Options FollowSymLinks
        AllowOverride All
        AcceptPathInfo On
        Require all granted
    </Directory>
</VirtualHost>

<VirtualHost *:${APACHE_HTTPS_PORT_NUMBER}>
    ServerName ${APACHE_PUBLIC_SERVER_NAME}
    DocumentRoot /bitnami/moodle
    DirectoryIndex index.php index.html
    ErrorLog /dev/stderr
    CustomLog /dev/stdout combined
    SSLEngine on
    SSLCertificateFile /tmp/moodle-apache/server.crt
    SSLCertificateKeyFile /tmp/moodle-apache/server.key
    <Directory />
        Require all denied
    </Directory>
    <Directory /bitnami/moodle>
        Options FollowSymLinks
        AllowOverride All
        AcceptPathInfo On
        Require all granted
    </Directory>
</VirtualHost>
HTTPD

cat > /usr/local/etc/php/conf.d/99-moodle.ini <<'PHP'
memory_limit = 256M
post_max_size = 40M
upload_max_filesize = 40M
max_input_vars = 5000
session.save_path = "/tmp/moodle-apache/session"
session.upload_progress.enabled = Off
log_errors = On
error_log = "/dev/stderr"
PHP

cat > /usr/local/bin/moodle-entrypoint <<'ENTRYPOINT'
#!/bin/sh
set -eu

case "${1:-apache2-foreground}" in
    httpd|apache2-foreground|/usr/local/bin/apache2-foreground|/opt/bitnami/scripts/moodle/run.sh)
        if [ "$#" -gt 0 ]; then shift; fi
        ;;
    *) exec "$@" ;;
esac

if [ "${1:-}" != '-t' ]; then
    if [ ! -r /bitnami/moodle/config.php ] || [ ! -r /bitnami/moodle/version.php ]; then
        echo 'Mount the initialized Moodle PVC at /bitnami/moodle (config.php and version.php are required).' >&2
        exit 1
    fi
    php -r '
        define("MOODLE_INTERNAL", true);
        if (!defined("MATURITY_STABLE")) {
            define("MATURITY_STABLE", 200);
        }
        require "/bitnami/moodle/version.php";
        $supported = isset($release, $version) && is_string($release) && is_numeric($version) &&
            ((preg_match("/^3\.10\.4(?:[\s+]|$)/", $release) && (float)$version === 2020110904.00) ||
             (preg_match("/^3\.10\.9(?:[\s+]|$)/", $release) && (float)$version === 2020110909.00));
        if (!$supported) {
            $detectedRelease = isset($release) && is_scalar($release) ? (string)$release : "(not set)";
            $detectedVersion = isset($version) && is_numeric($version)
                ? number_format((float)$version, 2, ".", "")
                : "(not set)";
            fwrite(STDERR, "Unsupported Moodle version in the mounted PVC.\n");
            fwrite(STDERR, "Detected release: $detectedRelease\n");
            fwrite(STDERR, "Detected version: $detectedVersion\n");
            fwrite(STDERR, "Accepted versions: Moodle 3.10.4 (2020110904.00), Moodle 3.10.9 (2020110909.00).\n");
            exit(1);
        }
    '
    if [ ! -d "$MOODLE_DATA_DIR" ] || [ ! -w "$MOODLE_DATA_DIR" ]; then
        echo "Moodle data directory is missing or not writable: $MOODLE_DATA_DIR" >&2
        exit 1
    fi
fi

export APACHE_HTTP_PORT_NUMBER="${APACHE_HTTP_PORT_NUMBER:-8080}"
export APACHE_HTTPS_PORT_NUMBER="${APACHE_HTTPS_PORT_NUMBER:-8443}"
umask 077
mkdir -p "$APACHE_RUN_DIR" "$APACHE_LOCK_DIR" "$APACHE_LOG_DIR" /tmp/moodle-apache/session
if [ ! -s /tmp/moodle-apache/server.crt ] || [ ! -s /tmp/moodle-apache/server.key ]; then
    openssl req -x509 -nodes -newkey rsa:2048 -days 365 -subj '/CN=localhost' \
        -keyout /tmp/moodle-apache/server.key -out /tmp/moodle-apache/server.crt \
        >/dev/null 2>&1
fi
umask 022
exec apache2-foreground "$@"
ENTRYPOINT
chmod 0755 /usr/local/bin/moodle-entrypoint
a2ensite moodle-container
umask 077
mkdir -p "$APACHE_RUN_DIR" "$APACHE_LOCK_DIR" "$APACHE_LOG_DIR" /tmp/moodle-apache/session
openssl req -x509 -nodes -newkey rsa:2048 -days 1 -subj '/CN=localhost' \
    -keyout /tmp/moodle-apache/server.key -out /tmp/moodle-apache/server.crt \
    >/dev/null 2>&1
apache2ctl -t
rm -rf /tmp/moodle-apache
APACHE

EXPOSE 8080 8443
USER 1001:0
ENTRYPOINT ["/usr/local/bin/moodle-entrypoint"]
CMD ["apache2-foreground"]
