FROM debian:stable-slim
RUN apt-get update \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends osslsigncode ca-certificates \
 && rm -rf /var/lib/apt/lists/*
COPY certs/extra-roots.pem /usr/local/share/ca-certificates/extra-roots.crt
RUN update-ca-certificates
ENTRYPOINT ["osslsigncode"]
