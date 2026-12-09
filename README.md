# Moodle 3.10.9 on the community mpyw PHP runtime

This `linux/amd64` image uses the community-maintained PHP 7.4 Apache image from GHCR, pinned to its verified `linux/amd64` manifest, `ghcr.io/mpyw/php-eol-cve-2026-109618-109619:7.4-apache@sha256:d28f3adc4ad5d021760d43d9976bab6139b7b5563411994ecf34c004aa2d4e64`. The pinned Moodle source image is used only as a build-time source for the bundled code; the production PVC supplies the mounted Moodle code at runtime.

The entrypoint accepts Moodle 3.10.4 (`2020110904.00`) and production Moodle 3.10.9 (`2020110909.00`, Build 20220117). It reports the detected release and version when rejecting a mismatch. It never rewrites mounted Moodle files, initializes Moodle, or runs a database upgrade.

The container runs as UID 1001, listens on HTTP 8080 and HTTPS 8443, and keeps the existing Bitnami Helm PVC paths `/bitnami/moodle` and `/bitnami/moodledata`. The data volume must be writable by UID 1001. It creates a self-signed certificate for HTTPS; keep the existing ingress or proxy TLS configuration and probes.

## PHP security coverage

The community-maintained mpyw image backports PHP 7.4 fixes for [CVE-2026-109618](https://nvd.nist.gov/vuln/detail/CVE-2026-109618) and [CVE-2026-109619](https://nvd.nist.gov/vuln/detail/CVE-2026-109619). See the [upstream image project](https://github.com/mpyw/php-eol-CVE-2026-109618-109619) for the patch details. PHP 7.4 and Debian Bullseye are end-of-life; the upstream project warns that only these CVE fixes are backported and other known issues remain.

## Build and publish

Pull requests and pushes to `main` build the `linux/amd64` image and run the smoke test over HTTP and HTTPS as UID 1001 using a disposable Moodle 3.10.9 fixture and volumes. To run the same checks locally with Docker, Bash, curl, and jq:

```bash
docker build --pull --platform linux/amd64 -t moodle-legacy:ci .
bash scripts/smoke-test.sh moodle-legacy:ci
```

The build verifies the PHP extensions required by this image. The smoke test confirms PHP executes as UID 1001 over both protocols, reports whether `imap`, `sodium`, and `tidy` load, and checks that the process can write to the disposable Moodle data volume. Its temporary `config.php` has no database settings.

To publish, open **Actions → Moodle container → Run workflow**, select the `main` branch, and start the run. Only a manual dispatch from `main` publishes, after the test job passes. It publishes the exact tested image to `ghcr.io/acdh-oeaw/moodle-legacy-image` using a unique tag of the form `3.10.9-mpyw-php74-<git-sha>-<run-id>-<run-attempt>`. The workflow uses `GITHUB_TOKEN`; no Docker Hub credentials or repository secrets are required. The run summary reports the full image name, tag, and registry digest.

## Helm image values and registry access

For the already-installed Bitnami Moodle chart, change only its image reference and preserve the existing configuration, database settings, PVCs, probes, and ingress. Use the exact tag shown in the successful publish run's summary:

```yaml
image:
  registry: ghcr.io
  repository: acdh-oeaw/moodle-legacy-image
  tag: "3.10.9-mpyw-php74-<git-sha>-<run-id>-<run-attempt>"
```

If the GHCR package is private, create a namespace-scoped Kubernetes pull secret using a GitHub token with `read:packages` access:

```bash
kubectl create secret docker-registry ghcr-pull \
  --namespace "$namespace" \
  --docker-server=ghcr.io \
  --docker-username="$GHCR_USERNAME" \
  --docker-password="$GHCR_READ_TOKEN"
```

Keep the token out of source control and shell history; use your approved secret-handling mechanism. Configure the installed chart to use that secret. Bitnami chart versions commonly expose `image.pullSecrets`; verify the installed chart's values and add:

```yaml
image:
  pullSecrets:
    - ghcr-pull
```

If the package is public, no pull secret is needed.

Set the public Apache server name in the chart's `extraEnvVars` so Apache-generated redirects use the public HTTPS URL rather than the container's backend port. For example:

```yaml
extraEnvVars:
  - name: APACHE_PUBLIC_SERVER_NAME
    value: "https://teach.dariah.eu:443"
```

Apache uses this value for `ServerName`, with canonical-name handling enabled and the backend's physical port excluded from generated URLs. The default is `localhost`; the container continues listening on HTTP 8080 and HTTPS 8443.

## PHP extensions

The build requires the Moodle runtime extensions `bcmath`, `curl`, `fileinfo`, `gd`, `gmp`, `intl`, `ldap`, `mbstring`, `mysqli`, `mysqlnd`, `openssl`, `PDO`, `pdo_mysql`, `pgsql`, `pcntl`, `posix`, `soap`, `xml`, `xmlrpc`, `xsl`, `zip`, and Zend OPcache. The smoke test reports optional `imap`, `sodium`, and `tidy` availability: this mpyw runtime includes `sodium`, but does not include `imap` or `tidy`. Moodle core's inbound-message tool uses a bundled Horde IMAP client, and no Moodle core `sodium_*` or PHP Tidy calls were found. An installed `auth/imap` plugin, CAS IMAP proxy, or third-party plugin that calls native `imap_*` needs `imap`; legacy HTML cleanup or conversion plugins may need `tidy`. Review the plugins and authentication methods on the existing PVC before switching.

## Stage, verify, and roll back

1. Use a staging release with a staging copy of the initialized Moodle database and both persistent volumes. Confirm the staging `config.php` points to staging, the data directory is writable by UID 1001, and the nodes support `linux/amd64`.
2. Record the current revision with `helm history "$release" -n "$namespace"`. Set `chart` and `chart_version` to the exact Bitnami chart and version already installed, and set `tag` to the published tag. Render and review the image-only change before applying it. If the GHCR package is private, also configure the pull secret as described above.
3. Switch the existing staging release:

   ```bash
   helm upgrade "$release" "$chart" --version "$chart_version" -n "$namespace" \
     --reuse-values --set-string image.registry=ghcr.io \
     --set-string image.repository=acdh-oeaw/moodle-legacy-image \
     --set-string image.tag="$tag" \
     --wait --timeout 10m
   ```

   If the installed chart has an `image.digest` override, clear it or set it to the published digest so it does not override the tag. Inspect the rendered workload for command, port, or TLS customizations and confirm both PVCs remain mounted.
4. Verify the pods become Ready and their image ID matches the published digest. Check Moodle login, an existing course, file upload/download, and the deployment's scheduled jobs, authentication methods, and plugins. Check logs for PHP errors or an unexpected upgrade prompt. Only after staging passes should the same image-only change be applied to production.
5. To roll back, use the revision recorded for that release:

   ```bash
   helm rollback "$release" "$previous_revision" -n "$namespace" --wait --timeout 10m
   ```

   A Helm rollback restores the previous release configuration, including its image. Database and PVC contents are independent of Helm revisions.
