# =============================================================================
# Multi-stage Dockerfile: FreeSWITCH 1.10 with mod_agora
# =============================================================================
# Stage 1 (builder): Compile mod_agora.so against FreeSWITCH headers + Agora SDK
# Stage 2 (runtime): Minimal FreeSWITCH image with mod_agora and all assets
# =============================================================================

# ---------------------------------------------------------------------------
# Stage 1: Builder — compile mod_agora.so
# ---------------------------------------------------------------------------
FROM debian:bookworm AS builder

ENV DEBIAN_FRONTEND=noninteractive

# Use Aliyun mirror for faster package downloads in China mainland
RUN sed -i 's|deb.debian.org|mirrors.aliyun.com|g' /etc/apt/sources.list.d/debian.sources

# Install FreeSWITCH 1.10 build dependencies
RUN apt-get update && apt-get install -y --no-install-recommends \
    build-essential \
    pkg-config \
    uuid-dev \
    zlib1g-dev \
    libjpeg-dev \
    libsqlite3-dev \
    libcurl4-openssl-dev \
    libpcre3-dev \
    libspeexdsp-dev \
    libspeex-dev \
    libldns-dev \
    libedit-dev \
    libtiff-dev \
    yasm \
    libopus-dev \
    libsndfile1-dev \
    unzip \
    libavformat-dev \
    libswscale-dev \
    liblua5.2-dev \
    liblua5.2-0 \
    cmake \
    libpq-dev \
    unixodbc-dev \
    autoconf \
    automake \
    libtool \
    libxml2-dev \
    libreadline-dev \
    libopusfile-dev \
    wget \
    git \
    ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# ---------------------------------------------------------------------------
# FreeSWITCH 1.10.10 source (needed for headers + libs to compile mod_agora)
# ---------------------------------------------------------------------------
# Pre-download the tarball into sip-convo/ to avoid slow in-build wget:
#   wget https://files.freeswitch.org/releases/freeswitch/freeswitch-1.10.10.-release.tar.gz
# If the local file exists it will be COPYed; otherwise fall back to wget.
# ---------------------------------------------------------------------------
WORKDIR /usr/src

# Strategy: COPY local tarball if available, otherwise wget as fallback
COPY freeswitch-1.10.10.-release.tar.gz* /usr/src/
RUN if [ -f /usr/src/freeswitch-1.10.10.-release.tar.gz ]; then \
        echo "Using pre-downloaded FreeSWITCH tarball"; \
    else \
        echo "Downloading FreeSWITCH tarball (slow from China, consider pre-downloading)..."; \
        wget -q https://files.freeswitch.org/releases/freeswitch/freeswitch-1.10.10.-release.tar.gz; \
    fi \
    && tar -xzf freeswitch-1.10.10.-release.tar.gz \
    && rm freeswitch-1.10.10.-release.tar.gz

# Build SpanDSP (FreeSWITCH dependency)
# Pre-download option: git clone https://github.com/freeswitch/spandsp.git && tar czf spandsp.tar.gz spandsp/
COPY spandsp.tar.gz* /usr/src/
RUN if [ -f /usr/src/spandsp.tar.gz ]; then \
        echo "Using pre-downloaded spandsp"; \
        tar -xzf spandsp.tar.gz && rm spandsp.tar.gz; \
    else \
        git clone https://github.com/freeswitch/spandsp.git; \
    fi \
    && cd spandsp \
    && git config --global --add safe.directory /usr/src/spandsp \
    && git checkout 0d2e6ac \
    && libtoolize --force --copy \
    && ./bootstrap.sh \
    && ./configure \
    && make -j$(nproc) \
    && make install \
    && ldconfig

# Build Sofia-SIP (FreeSWITCH dependency)
# Pre-download option: wget https://github.com/freeswitch/sofia-sip/archive/master.tar.gz -O sofia-sip.tar.gz
COPY sofia-sip.tar.gz* /usr/src/
RUN if [ -f /usr/src/sofia-sip.tar.gz ]; then \
        echo "Using pre-downloaded sofia-sip"; \
    else \
        wget -q "https://github.com/freeswitch/sofia-sip/archive/master.tar.gz" -O /usr/src/sofia-sip.tar.gz; \
    fi \
    && tar -xzf /usr/src/sofia-sip.tar.gz \
    && rm /usr/src/sofia-sip.tar.gz \
    && cd sofia-sip-master \
    && ./bootstrap.sh || true \
    && cp ../spandsp/ltmain.sh . 2>/dev/null || libtoolize --force --copy \
    && autoreconf --force --install \
    && ./configure \
    && make -j$(nproc) \
    && make install \
    && ldconfig

# Prepare Lua 5.2 for FreeSWITCH build
RUN cp /usr/include/lua5.2/*.h /usr/src/freeswitch-1.10.10.-release/src/mod/languages/mod_lua/ \
    && ln -sf /usr/lib/x86_64-linux-gnu/liblua5.2.so /usr/lib/x86_64-linux-gnu/liblua.so

# Configure and build FreeSWITCH (produces libfreeswitch.la needed by mod_agora)
WORKDIR /usr/src/freeswitch-1.10.10.-release

# Remove problematic modules
RUN sed -i '/mod_signalwire/d' modules.conf \
    && sed -i '/mod_verto/d' modules.conf \
    && sed -i '/mod_av/d' modules.conf \
    && echo "languages/mod_lua" >> modules.conf

ENV PKG_CONFIG_PATH=/usr/lib/x86_64-linux-gnu/pkgconfig \
    LUA_CFLAGS="-I/usr/include/lua5.2" \
    LUA_LIBS="-llua5.2" \
    CPPFLAGS="-I/usr/include/lua5.2" \
    LDFLAGS="-L/usr/lib/x86_64-linux-gnu"

RUN autoreconf --force --install \
    && ./configure \
        --prefix=/usr/local/freeswitch \
        --enable-core-odbc-support \
        --enable-zrtp \
        --disable-fhs \
        --with-openssl \
        --enable-64 \
        --with-lua=/usr/include/lua5.2 \
        LUA_CFLAGS="-I/usr/include/lua5.2" \
        LUA_LIBS="-llua5.2"

# Build FreeSWITCH core + modules (full build needed for libfreeswitch.la)
RUN make -j$(nproc) && make install && ldconfig

# ---------------------------------------------------------------------------
# Download and install Agora RTC SDK
# ---------------------------------------------------------------------------
# NOTE: Update this URL to the latest Agora RTC SDK release for your platform
ARG AGORA_SDK_URL="https://download.agora.io/rtsasdk/release/Agora-RTC-x86_64-linux-gnu-v4.4.32-20250425_144419-675648.tgz"

RUN mkdir -p /usr/src/agora_sdk \
    && cd /usr/src \
    && wget -q "${AGORA_SDK_URL}" -O agora-sdk.tgz \
    && tar -xzf agora-sdk.tgz \
    && rm agora-sdk.tgz \
    && mv Agora-RTC-*/ agora_rtc_sdk/ || true

# Install Agora SDK shared libraries to /usr/local/agora
RUN mkdir -p /usr/local/agora \
    && cp /usr/src/agora_rtc_sdk/agora_sdk/*.so /usr/local/agora/ \
    && ldconfig /usr/local/agora

# ---------------------------------------------------------------------------
# Add mod_agora to FreeSWITCH build system and compile
# ---------------------------------------------------------------------------
COPY mod_agora/ /usr/src/freeswitch-1.10.10.-release/src/mod/applications/mod_agora/

# Add mod_agora to configure.ac and modules.conf
RUN cd /usr/src/freeswitch-1.10.10.-release \
    && if ! grep -q "src/mod/applications/mod_agora/Makefile" configure.ac; then \
        sed -i '/src\/mod\/applications\/mod_commands\/Makefile/a src/mod/applications/mod_agora/Makefile' configure.ac; \
    fi \
    && if ! grep -q "applications/mod_agora" modules.conf; then \
        sed -i '/applications\/mod_commands/a applications/mod_agora' modules.conf; \
    fi

# Reconfigure and build mod_agora
RUN cd /usr/src/freeswitch-1.10.10.-release \
    && autoreconf --force --install \
    && ./configure \
        --prefix=/usr/local/freeswitch \
        --enable-core-odbc-support \
        --enable-zrtp \
        --disable-fhs \
        --with-openssl \
        --enable-64 \
        --with-lua=/usr/include/lua5.2 \
        LUA_CFLAGS="-I/usr/include/lua5.2" \
        LUA_LIBS="-llua5.2" \
    && make mod_agora \
    && make mod_agora-install

# Verify mod_agora.so was built
RUN test -f /usr/local/freeswitch/mod/mod_agora.so \
    && echo "mod_agora.so built successfully"

# ---------------------------------------------------------------------------
# Stage 2: Runtime — minimal FreeSWITCH image with mod_agora
# ---------------------------------------------------------------------------
FROM debian:bookworm-slim AS runtime

ENV DEBIAN_FRONTEND=noninteractive

# Use Aliyun mirror for faster package downloads in China mainland
RUN sed -i 's|deb.debian.org|mirrors.aliyun.com|g' /etc/apt/sources.list.d/debian.sources

# Install only runtime dependencies (no build tools)
RUN apt-get update && apt-get install -y --no-install-recommends \
    liblua5.2-0 \
    libsqlite3-0 \
    libcurl4 \
    libpcre3 \
    libspeexdsp1 \
    libspeex1 \
    libldns3 \
    libedit2 \
    libtiff6 \
    libopus0 \
    libsndfile1 \
    libavformat59 \
    libswscale6 \
    libpq5 \
    unixodbc \
    libxml2 \
    libreadline8 \
    libopusfile0 \
    libuuid1 \
    ca-certificates \
    && rm -rf /var/lib/apt/lists/*

# Copy the full FreeSWITCH installation from builder
COPY --from=builder /usr/local/freeswitch /usr/local/freeswitch

# Copy SpanDSP and Sofia-SIP shared libraries
COPY --from=builder /usr/local/lib/libspandsp* /usr/local/lib/
COPY --from=builder /usr/local/lib/libsofia* /usr/local/lib/

# Copy Agora SDK shared libraries
COPY --from=builder /usr/local/agora /usr/local/agora

# Add Agora SDK to library path
ENV LD_LIBRARY_PATH=/usr/local/agora:/usr/local/lib
RUN echo "/usr/local/agora" > /etc/ld.so.conf.d/agora.conf \
    && echo "/usr/local/lib" > /etc/ld.so.conf.d/local.conf \
    && ldconfig

# Create convenience symlinks
RUN ln -sf /usr/local/freeswitch/bin/fs_cli /usr/bin/fs_cli \
    && ln -sf /usr/local/freeswitch/bin/freeswitch /usr/sbin/freeswitch

# ---------------------------------------------------------------------------
# Copy application assets into the image
# ---------------------------------------------------------------------------

# Copy Lua scripts to FreeSWITCH scripts directory
COPY scripts/ /usr/local/freeswitch/scripts/

# Install json.lua to Lua 5.2 system path (required by scripts)
RUN mkdir -p /usr/local/share/lua/5.2 \
    && cp /usr/local/freeswitch/scripts/json.lua /usr/local/share/lua/5.2/

# Copy dialplan/config XML files to FreeSWITCH conf directory
COPY conf/00_inbound_did.xml /usr/local/freeswitch/conf/dialplan/public/00_inbound_did.xml
COPY conf/pstn_outbound.xml  /usr/local/freeswitch/conf/dialplan/pstn_outbound.xml
COPY conf/sip_outbound.xml   /usr/local/freeswitch/conf/dialplan/sip_outbound.xml
COPY conf/agora.conf.xml     /usr/local/freeswitch/conf/autoload_configs/agora.conf.xml
COPY conf/event_socket.conf.xml /usr/local/freeswitch/conf/autoload_configs/event_socket.conf.xml

# Ensure mod_event_socket, mod_lua and mod_agora are loaded on startup
RUN MODULES_CONF="/usr/local/freeswitch/conf/autoload_configs/modules.conf.xml" \
    && if ! grep -q "mod_event_socket" "$MODULES_CONF"; then \
        sed -i '/<load module="mod_dptools"\/>/a \    <load module="mod_event_socket"\/>' "$MODULES_CONF"; \
    fi \
    && if ! grep -q "mod_lua" "$MODULES_CONF"; then \
        sed -i '/<load module="mod_dptools"\/>/a \    <load module="mod_lua"\/>' "$MODULES_CONF"; \
    fi \
    && if ! grep -q "mod_agora" "$MODULES_CONF"; then \
        sed -i '/<load module="mod_lua"\/>/a \    <load module="mod_agora"\/>' "$MODULES_CONF"; \
    fi

# Copy sound files to FreeSWITCH sounds directory
RUN mkdir -p /usr/local/freeswitch/sounds/agora
COPY sounds/ /usr/local/freeswitch/sounds/agora/

# Copy media files to FreeSWITCH sounds directory (organized by customer)
COPY media/ /usr/local/freeswitch/sounds/agora/media/

# ---------------------------------------------------------------------------
# Expose ports
# ---------------------------------------------------------------------------
# ESL (Event Socket Layer) — remote control interface for call-manager
EXPOSE 8021/tcp

# SIP signaling
EXPOSE 5060/udp
EXPOSE 5060/tcp
EXPOSE 5080/udp
EXPOSE 5080/tcp

# RTP media
EXPOSE 16384-32768/udp

# ---------------------------------------------------------------------------
# Entrypoint
# ---------------------------------------------------------------------------
# -nonat: disable NAT traversal (handled by Docker networking / host mode)
# -nf:    run in foreground (required for Docker)
ENTRYPOINT ["freeswitch", "-nonat", "-nf"]
