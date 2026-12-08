FROM debian:13.8-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends freeradius eapoltest openssl \
    && rm -rf /var/lib/apt/lists/* \
    && rm -f /etc/freeradius/3.0/sites-enabled/default /etc/freeradius/3.0/sites-enabled/inner-tunnel

COPY eap.conf /etc/freeradius/3.0/mods-available/eap
COPY demo-radius.conf /etc/freeradius/3.0/sites-enabled/ctf-demo
COPY entrypoint.sh /usr/local/bin/ctf-radius
COPY test-eap.sh /usr/local/bin/ctf-test-eap

RUN sed -i 's/\r$//' /usr/local/bin/ctf-radius /usr/local/bin/ctf-test-eap \
    && chmod 0755 /usr/local/bin/ctf-radius /usr/local/bin/ctf-test-eap

ENTRYPOINT ["/usr/local/bin/ctf-radius"]
