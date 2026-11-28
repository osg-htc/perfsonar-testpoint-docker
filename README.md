# perfSONAR 5.X Testpoint docker container

## OSG image (hub.opensciencegrid.org/osg-htc/perfsonar-testpoint)

The OSG image is the upstream systemd testpoint with a small layer on top (`Dockerfile.patched`, files in `osg/`). Deployment instructions are at https://osg-htc.org/networking/.

- **Exporter access.** `/node_exporter`, `/perfsonar_host_exporter` and `/metrics` are restricted to loopback plus the networks in `/etc/apache2/osg/exporter-allow.conf` (default: AGLT2, where the OSG/WLCG central perfSONAR monitoring runs, and CERN). The rules are in `/etc/apache2/conf-enabled/osg-exporter-acl.conf`, so they apply even where a host-side `default-ssl.conf` is mounted. To use your own list, bind-mount a file of `Require ip ...` lines over `/etc/apache2/osg/exporter-allow.conf` and reload Apache. Everything else, including pScheduler, stays open.
- **Per-instance secrets.** At container start, `osg-instance-secrets.service` gives each container its own pScheduler database password and snakeoil TLS key, replacing the ones generated when the image was built (which every pulled image shares). A recreated container gets new ones; a restarted container keeps its own.
- **Certificates.** At every start, `osg-container-setup.service` points Apache at a Let's Encrypt certificate when `/etc/letsencrypt` is mounted (`SERVER_FQDN` if set, else the certificate named after the host, else the only one present), and at the snakeoil certificate otherwise. The choice is written to `/etc/apache2/osg/tls.conf`, which `default-ssl.conf` includes, so hosts need not mount or patch `default-ssl.conf` or `/var/www/html`. After a renewal, reload Apache (`podman exec perfsonar-testpoint systemctl reload apache2`).
- **Persisted state.** Hosts may bind-mount `/var/lib/perfsonar/lsregistrationdaemon` (LS client UUID and record keys) and `/var/lib/perfsonar/psconfig`; the setup unit gives them to the `perfsonar` user.
- **Logs.** Apache's logrotate uses `copytruncate` (the image's `policy-rc.d` blocks the usual reload).
- **No port 80.** Apache listens on 443 only.
- **Metrics.** node_exporter's systemd collector matches this container's unit names (`apache2`, `owamp-server`, `twamp-server`, `postgresql@<ver>-main`, `pscheduler-*`, `psconfig-*`, `osg-*`), and its textfile collector reads `/var/lib/prometheus/node-exporter`. At start the container writes `osg-container.prom` there: `perfsonar_tp_image_build_info{perfsonar_version,osg_build,features}` and `perfsonar_tp_tls_info{source,name}` (Let's Encrypt or snakeoil). Hosts can bind-mount a directory there (read-write) and drop their own `.prom` files in it; the OSG install scripts use it for time sync, image digest, update and health-monitor results, and certificate expiry. All of it appears under `/node_exporter/metrics`, behind the exporter ACL.
- **Metadata.** `https://<host>/osg/testpoint.json` (schema `osg-testpoint/1`, refreshed every 10 minutes, same allow-list as the exporters) describes the testpoint: perfSONAR version, OSG build and features, site, administrator, location and projects (from the Lookup Service settings), the names and addresses registered per NIC, interfaces, pSConfig remotes, clock state (the sync source and stratum from the host's chrony when pScheduler cannot see it, e.g. `PHC0` for PTP), service states, and, when the host provides them, the image digest, chrony, flowd-go and helper script versions. Its `summary` block has the toolkit summary's field names (`external_address`, `administrator`, `config.site_name`, `location`, `ntp`, `templates`, ...) with correct values, for consumers that read `/toolkit/services/host.cgi?method=get_summary` today; on testpoints that call takes about 15 s and reports NTP, services and the external address wrongly.
- **Detection.** The label `org.osg-htc.testpoint.features` lists these features (`exporter-acl instance-secrets tls-auto state-dirs textfile metadata`) for deployment scripts.

### Tags and releases

| Tag | Meaning |
| :--- | :--- |
| `production` (and `latest`) | What sites should run. Moved only by `promote-tag.yml`, after a canary soak. |
| `test` | Canary channel: the newest smoke-tested build. Hosts on `:test` take it at their next auto-update. |
| `X.Y.Z-osgN` | One build, never moved. `X.Y.Z` is the `perfsonar-testpoint` package version inside the image; `N` counts OSG builds of that version. |

Release flow:

1. **Build.** `build-osg-image.yml` builds the OSG layer for amd64 and arm64 on the upstream image pinned by digest in `osg/BASE_IMAGE`, applies pending apt updates, and runs `.github/scripts/smoke-test.sh` on each architecture: systemd healthy, per-instance secrets replaced, no port 80, `/pscheduler/` answering, node_exporter seeing the container's units and a host textfile directory, `/osg/testpoint.json` served behind the allow-list, exporters open to loopback and an allowed client and 403 to anyone else, `pscheduler troubleshoot` passing. It then publishes `X.Y.Z-osgN` and `test`. It runs every Monday (security refresh) and on demand; it publishes only when the content changed (base digest, OSG layer or installed packages), and pull requests that touch the layer get the build and smoke test without publishing.
2. **Soak.** Run a canary host on `:test` for a day or so.
3. **Promote.** Run `promote-tag.yml` with source `X.Y.Z-osgN`, the index digest from the build summary as `expected_digest`, target `production` and additional tag `latest`. It resolves the source once and points every target at that digest.

To move to a new upstream release, update `osg/BASE_IMAGE` (`repo:tag@sha256:<index digest>`) in a pull request. `build-patched-image.yml` remains as a fallback that builds the upstream image from source (a tag or a branch) when no upstream image is published; it is amd64 only and has no smoke test.

Images carry OCI labels: `org.opencontainers.image.version` (perfSONAR version), `.revision` (this repository's commit), `.base.name` and `.base.digest`, plus `org.osg-htc.testpoint.content-sha256` (the content key) and `org.osg-htc.testpoint.build` (the workflow run).

## Upstream

Please submit problems to:
  https://github.com/perfsonar/perfsonar-testpoint-docker/issues

The docker container runs all perfSONAR 5.x Services in the "Testpoint" bundle, as described at:
http://docs.perfsonar.net/install_options.html

This can be used to run perfSONAR 5.x Testpoint services on any OS that supports docker.

## Running the Docker Container

### Systemd-based Version (Recommended)

We recommend using the systemd-based version of the Docker container due to its better stability. However, as this version requires the host to support [cgroups v2](https://docs.kernel.org/admin-guide/cgroup-v2.html), a supervisord-based version is also provided.

To run the systemd-based version, follow these steps:

Docker version required >= 20.0.0
```bash
docker pull perfsonar/testpoint:systemd  
docker run -td --name perfsonar-testpoint --net=host --tmpfs /run --tmpfs /run/lock --tmpfs /tmp -v /sys/fs/cgroup:/sys/fs/cgroup:rw -v ./compose/psconfig:/etc/perfsonar/psconfig --cgroupns host perfsonar/testpoint:systemd
```

Or, build and run it using [docker compose](https://docs.docker.com/compose/) >= 2.16.0:
```bash
docker compose -f docker-compose.systemd.yml build 
docker compose -f docker-compose.systemd.yml up -d
```

### Supervisord-based Version

If you prefer to use the supervisord-based version of the Docker container, you can follow these steps:

```bash
docker pull perfsonar/testpoint
docker run -d --name perfsonar-testpoint --net=host -v ./compose/psconfig:/etc/perfsonar/psconfig perfsonar/testpoint
```

Or, build and run it using docker compose:
```bash
docker compose -f docker-compose.yml build
docker compose -f docker-compose.yml up -d
```

## Lookup Service Registration

To register your perfSONAR testpoint, start a container shell, and edit the file
`/etc/perfsonar/lsregistrationdaemon.conf` with the location and administrator information for your site.

If this host will be part of a centrally configured mesh, also edit the file 
`/etc/perfsonar/meshconfig-agent.conf`, and update the **configuration_url**.

```bash
docker exec -it perfsonar-testpoint bash
```

After editing the configuration files, exit the container and restart it.
```bash
docker restart perfsonar-testpoint
```

If you want to persist these settings even after the container is removed, you can commit the running container.
```bash
docker commit -m "added config settings" CONTAINER_ID perfsonar/testpoint
```

## Testing

Test the perfSONAR tools from another host with pscheduler and owamp installed:
```bash
owping hostname

pscheduler task clock --source hostname --dest localhost
pscheduler task throughput --dest hostname
```

## Troubleshooting

To get a shell in the Docker container on your host, run `docker ps -a` to get your container ID, 
and then run:
```bash
docker exec -it CONTAINER_ID bash
```

## Notes:
The perfSONAR hostname/IP is assumed to be the same as the base host. To use a different
name/IP for the perfSONAR container, see: https://docs.docker.com/articles/networking/
It also assumes the base host is running NTP, and not running httpd, postgres, or anything else 
listening on the list of ports below.

## Security:
Make sure the following ports are allowed by the base host:

pScheduler: 443
owamp:861, 8760-9960 (tcp and udp)
twamp: 862, 18760-19960 (tcp and udp)
simplestream: 5890-5900
nuttcp: 5000, 5101
iperf2: 5001
iperf3: 5201
ntp: 123 (udp)

See: http://www.perfsonar.net/deploy/security-considerations/


