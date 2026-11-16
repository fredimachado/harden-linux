# The "fresh VPS": a stock-looking Ubuntu image running real systemd as PID 1.
ARG BASE_IMAGE=ubuntu:24.04
FROM ${BASE_IMAGE}

ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        systemd systemd-sysv dbus openssh-server sudo ca-certificates curl iproute2 python3 \
    && rm -rf /var/lib/apt/lists/*

# Container base images forbid starting services on package install; a real VPS does not.
RUN rm -f /usr/sbin/policy-rc.d

# Provider-style access: root with a password, password logins allowed (like a cloud-init image).
RUN echo 'root:harness-root-pw' | chpasswd \
    && printf 'PasswordAuthentication yes\nPermitRootLogin yes\n' > /etc/ssh/sshd_config.d/50-cloud-init.conf \
    && mkdir -p /run/sshd

# Non-root sudo user without any authorized key (the harness installs one on demand).
RUN id ubuntu >/dev/null 2>&1 || useradd -m -s /bin/bash ubuntu \
    && usermod -aG sudo ubuntu \
    && echo 'ubuntu ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/90-ubuntu \
    && chmod 0440 /etc/sudoers.d/90-ubuntu

# Units that make no sense inside a container.
RUN systemctl mask getty.target console-getty.service systemd-udevd.service systemd-udev-trigger.service

STOPSIGNAL SIGRTMIN+3
CMD ["/sbin/init"]
