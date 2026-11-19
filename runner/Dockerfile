FROM python:3.13-slim-trixie

RUN apt-get update \
    && apt-get install -y --no-install-recommends openssh-client sshpass openssl \
    && rm -rf /var/lib/apt/lists/*

COPY runner/requirements.txt /tmp/requirements.txt
RUN pip install --no-cache-dir -r /tmp/requirements.txt

ENV ANSIBLE_COLLECTIONS_PATH=/usr/share/ansible/collections
COPY requirements.yml /tmp/collections.yml
RUN ansible-galaxy collection install -r /tmp/collections.yml -p /usr/share/ansible/collections

# No ENTRYPOINT: the e2e harness runs other commands in this image.
COPY runner/entrypoint.sh /usr/local/bin/harden-entrypoint
COPY runner/setup.py /usr/local/bin/harden-setup
RUN chmod 0755 /usr/local/bin/harden-entrypoint /usr/local/bin/harden-setup

WORKDIR /work
