# Original credit: https://github.com/jpetazzo/dockvpn

ARG ALPINE_IMAGE=alpine:3.25@sha256:69447917796609cfd4bc55d0e4989e311549510ca3c5ee4eb768e25dce5f78bc
ARG OPENVPN_VERSION=2.7.10
ARG OPENVPN_SHA256=0584613ade97a5ab67bf3e7b99feaaf6a70d50f8a2600a66cc32ed2458d64d63

# Stage 1: Compile OpenVPN and its auth-pam plugin from verified source
FROM ${ALPINE_IMAGE} AS builder

ARG OPENVPN_VERSION
ARG OPENVPN_SHA256

RUN apk add --no-cache \
        build-base \
        ca-certificates \
        curl \
        libcap-ng-dev \
        libnl3-dev \
        linux-headers \
        linux-pam-dev \
        lz4-dev \
        lzo-dev \
        openssl-dev \
        pkgconfig

WORKDIR /usr/src

RUN set -eux; \
    tarball="openvpn-${OPENVPN_VERSION}.tar.gz"; \
    curl -fsSL --proto '=https' --tlsv1.2 \
        "https://github.com/OpenVPN/openvpn/releases/download/v${OPENVPN_VERSION}/${tarball}" \
        -o "${tarball}"; \
    echo "${OPENVPN_SHA256}  ${tarball}" | sha256sum -c -; \
    tar -xzf "${tarball}"; \
    cd "openvpn-${OPENVPN_VERSION}"; \
    CFLAGS="-O2 -fstack-protector-strong -D_FORTIFY_SOURCE=2" \
    LDFLAGS="-Wl,-z,relro,-z,now" \
    ./configure \
        --prefix=/usr \
        --sysconfdir=/etc/openvpn \
        --mandir=/usr/share/man \
        --enable-plugins \
        --enable-plugin-auth-pam \
        --disable-plugin-down-root \
        --enable-lzo \
        --enable-lz4 \
        --enable-dco; \
    make -j"$(nproc)"; \
    make DESTDIR=/install install; \
    strip /install/usr/sbin/openvpn /install/usr/lib/openvpn/plugins/openvpn-plugin-auth-pam.so; \
    rm -rf /install/usr/include /install/usr/share /install/usr/lib/openvpn/plugins/*.la

# Stage 2: Minimal runtime image
FROM ${ALPINE_IMAGE}

LABEL maintainer="Wojtek Szyjka <kontakt@wojciechszyjka.pl>"

# Runtime dependencies only (OpenVPN and auth-pam plugin are compiled in builder stage)
RUN apk add --no-cache \
        bash \
        easy-rsa \
        google-authenticator \
        iptables \
        libcap-ng \
        libnl3 \
        libqrencode \
        linux-pam \
        lz4-libs \
        lzo \
        openssl && \
    ln -s /usr/share/easy-rsa/easyrsa /usr/local/bin/easyrsa && \
    mkdir -p /etc/openvpn

COPY --from=builder /install/usr/sbin/openvpn /usr/sbin/openvpn
COPY --from=builder /install/usr/lib/openvpn/plugins/openvpn-plugin-auth-pam.so /usr/lib/openvpn/plugins/openvpn-plugin-auth-pam.so

# Needed by scripts
ENV OPENVPN=/etc/openvpn
ENV EASYRSA=/usr/share/easy-rsa \
    EASYRSA_CRL_DAYS=3650 \
    EASYRSA_PKI=$OPENVPN/pki

VOLUME ["/etc/openvpn"]

# Internally uses port 1194/udp, remap using `docker run -p 443:1194/tcp`
EXPOSE 1194/udp

CMD ["ovpn_run"]

COPY ./bin /usr/local/bin
RUN chmod 0755 /usr/local/bin/*

# Add support for OTP authentication using a PAM module
COPY ./otp/openvpn /etc/pam.d/openvpn
