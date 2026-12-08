FROM debian:13.8-slim AS common
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl openssl python3 \
    && rm -rf /var/lib/apt/lists/*
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
WORKDIR /app

FROM common AS squid
RUN apt-get update \
    && apt-get install -y --no-install-recommends squid-openssl \
    && rm -rf /var/lib/apt/lists/*
RUN curl --fail --silent --show-error --location \
      https://download.webmin.com/developers-key.asc \
      -o /usr/share/keyrings/webmin-developers.asc \
    && printf '%s\n' 'deb [signed-by=/usr/share/keyrings/webmin-developers.asc] https://download.webmin.com/download/newkey/repository stable contrib' \
      > /etc/apt/sources.list.d/webmin.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends webmin=2.680 \
    && test -f /usr/share/webmin/squid/module.info \
    && rm -rf /var/lib/apt/lists/*
RUN apt-get update \
    && apt-get install -y --no-install-recommends iproute2 \
    && rm -rf /var/lib/apt/lists/*
COPY squid.conf /app/ctf.conf
COPY proxy.py /app/proxy.py
CMD ["python3", "/app/proxy.py"]
