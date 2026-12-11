# The "fresh VPS": a stock-looking server image running real systemd as PID 1. Ubuntu server images
# come with sudo and python3; a stock Debian one has neither, and the playbook has to cope (stage 1
# installs python3 and sudo), so only Ubuntu gets them here.
#
# Three stages: "base" is the server; "apt-seed" only exists to download the .deb files of the
# packages the playbook installs; the last stage is base plus those files in /var/cache/apt/archives.
ARG BASE_IMAGE=ubuntu:24.04

FROM ${BASE_IMAGE} AS base

ENV DEBIAN_FRONTEND=noninteractive
RUN . /etc/os-release \
    && extras="" && if [ "$ID" = ubuntu ]; then extras="sudo python3"; fi \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
        systemd systemd-sysv dbus openssh-server ca-certificates curl iproute2 $extras \
    && rm -rf /var/lib/apt/lists/*

# Container base images ship docker-clean, which empties /var/cache/apt/archives after every apt run;
# a real server has no such file, and without it the .deb files of the last stage can be used.
# (Removed after the install above, so the packages of the base itself are not cached.)
RUN rm -f /etc/apt/apt.conf.d/docker-clean

# Container base images forbid starting services on package install; a real VPS does not.
RUN rm -f /usr/sbin/policy-rc.d

# Provider-style access: root with a password, password logins allowed (like a cloud-init image).
RUN echo 'root:harness-root-pw' | chpasswd \
    && printf 'PasswordAuthentication yes\nPermitRootLogin yes\n' > /etc/ssh/sshd_config.d/50-cloud-init.conf \
    && mkdir -p /run/sshd

# Ubuntu: a non-root sudo user without any authorized key (the harness installs one on demand).
RUN . /etc/os-release \
    && if [ "$ID" = ubuntu ]; then \
         id ubuntu >/dev/null 2>&1 || useradd -m -s /bin/bash ubuntu; \
         usermod -aG sudo ubuntu; \
         echo 'ubuntu ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/90-ubuntu; \
         chmod 0440 /etc/sudoers.d/90-ubuntu; \
       fi

# Units that make no sense inside a container.
RUN systemctl mask getty.target console-getty.service systemd-udevd.service systemd-udev-trigger.service

STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]

# --- apt-seed: download, never install. Nothing of this stage reaches the image except the .deb files.
# It adds the two repositories the playbook adds (same URLs as roles/tailscale and roles/crowdsec),
# downloads the packages of apt-seed-packages.txt with their dependencies, the packages an upgrade
# would bring (os_baseline_upgrade_packages), and the previous Tailscale version (scenario 40 downgrades
# to it). SEED_REFRESH is only there to change the layer: set E2E_TARGET_SEED_REFRESH to anything new to
# download again (the cache is otherwise as old as the layer).
FROM base AS apt-seed
ARG SEED_REFRESH=0
COPY apt-seed-packages.txt /tmp/apt-seed-packages.txt
RUN set -eu; . /etc/os-release; echo "apt seed refresh: $SEED_REFRESH" \
    && install -d /usr/share/keyrings /etc/apt/keyrings \
    && curl -fsSL "https://pkgs.tailscale.com/stable/$ID/$VERSION_CODENAME.noarmor.gpg" \
         -o /usr/share/keyrings/tailscale-archive-keyring.gpg \
    && echo "deb [signed-by=/usr/share/keyrings/tailscale-archive-keyring.gpg] https://pkgs.tailscale.com/stable/$ID $VERSION_CODENAME main" \
         > /etc/apt/sources.list.d/tailscale.list \
    && curl -fsSL https://packagecloud.io/crowdsec/crowdsec/gpgkey \
         -o /etc/apt/keyrings/crowdsec_crowdsec-archive-keyring.asc \
    && echo "deb [signed-by=/etc/apt/keyrings/crowdsec_crowdsec-archive-keyring.asc] https://packagecloud.io/crowdsec/crowdsec/any/ any main" \
         > /etc/apt/sources.list.d/crowdsec_crowdsec.list \
    && apt-get update \
    && apt-get install -y --download-only $(grep -v '^#' /tmp/apt-seed-packages.txt) \
    && apt-get dist-upgrade -y --download-only \
    && newest="$(apt-cache policy tailscale | awk '/Candidate:/ {print $2}')" \
    && older="$(apt-cache madison tailscale | awk -v newest="$newest" '$3 != newest && !seen {print $3; seen = 1}')" \
    && [ -n "$older" ] \
    && (cd /var/cache/apt/archives && apt-get download "tailscale=$older") \
    && ls /var/cache/apt/archives/*.deb | wc -l

FROM base
COPY --from=apt-seed /var/cache/apt/archives/*.deb /var/cache/apt/archives/

# The harness's headscale serves its relay (DERP) over plain HTTP, and tailscaled dials relays with
# TLS. A real server reaches Tailscale's relays over TLS and needs none of this. Without a relay, a
# server whose firewall has nothing open for Tailscale cannot be reached again after a restart.
# In this stage, so the downloads of apt-seed stay cached.
RUN install -d /etc/systemd/system/tailscaled.service.d \
    && printf '[Service]\nEnvironment=TS_DEBUG_USE_DERP_HTTP=true\n' \
         > /etc/systemd/system/tailscaled.service.d/e2e-relay.conf
