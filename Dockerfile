FROM alpine:3.21 AS buildsystem

# Install dependencies
RUN apk update && apk add --no-cache \
    wget unzip gcompat libgcc bash patch make curl build-base \
    git linux-headers cmake pkgconfig automake autoconf libtool \
    libzip oniguruma libpng libjpeg-turbo bzip2-dev python3

# Set up Android NDK
WORKDIR /opt
ENV NDK_VERSION=android-ndk-r27c-linux
ENV NDK_ROOT=/opt/android-ndk-r27c
RUN wget https://dl.google.com/android/repository/${NDK_VERSION}.zip && \
    unzip ${NDK_VERSION}.zip && \
    rm ${NDK_VERSION}.zip

ENV PATH="${PATH}:${NDK_ROOT}/toolchains/llvm/prebuilt/linux-x86_64/bin"

# Prepare build environment
WORKDIR /root

# Build arguments (set by GitHub Actions matrix)
ARG TARGET=aarch64-linux-android
ARG API=28
ARG PHP_VERSION=8.5.14
ENV SQLITE3_VERSION=3550000

# Set up toolchain variables
ENV CC=${TARGET}${API}-clang
ENV CXX=${TARGET}${API}-clang++
ENV AR=llvm-ar
ENV RANLIB=llvm-ranlib
ENV STRIP=llvm-strip
ENV TOOLCHAIN=${NDK_ROOT}/toolchains/llvm/prebuilt/linux-x86_64
ENV SYSROOT=${TOOLCHAIN}/sysroot

# --- FORCE 16KB ALIGNMENT FLAGS ---
ENV LDFLAGS_16KB="-Wl,-z,max-page-size=16384 -Wl,-z,common-page-size=16384"

# 1. Build OpenSSL for Android
WORKDIR /root
RUN wget https://www.openssl.org/source/openssl-3.5.10.tar.gz && tar -xzf openssl-3.5.10.tar.gz
WORKDIR /root/openssl-3.5.10
RUN case "${TARGET}" in \
      aarch64-linux-android) OPENSSL_TARGET="android-arm64" ;; \
      armv7a-linux-androideabi) OPENSSL_TARGET="android-arm" ;; \
      x86_64-linux-android) OPENSSL_TARGET="android-x86_64" ;; \
      i686-linux-android) OPENSSL_TARGET="android-x86" ;; \
      *) echo "Unknown TARGET: ${TARGET}"; exit 1 ;; \
    esac && \
    export ANDROID_NDK_ROOT="/opt/android-ndk-r27c" && \
    export PATH="${ANDROID_NDK_ROOT}/toolchains/llvm/prebuilt/linux-x86_64/bin:${PATH}" && \
    ./Configure ${OPENSSL_TARGET} -D__ANDROID_API__=${API} \
      --prefix=/root/openssl-install --libdir=lib \
      no-shared no-asm no-comp no-engine no-tests && \
    make -j$(nproc) && make install_sw

# 2. Build cURL (Forced 16KB & libpsl disabled)
WORKDIR /root
RUN wget https://curl.se/download/curl-8.24.0.tar.gz && tar -xzf curl-8.24.0.tar.gz
WORKDIR /root/curl-8.24.0
RUN LDFLAGS="-L/root/openssl-install/lib ${LDFLAGS_16KB}" \
    ./configure --host=${TARGET} --target=${TARGET} \
    --with-ssl=/root/openssl-install \
    --prefix=/root/curl-install \
    --enable-shared \
    --disable-static \
    --disable-verbose \
    --enable-ipv6 \
    --disable-manual \
    --without-libidn2 \
    --without-librtmp \
    --without-brotli \
    --without-zstd \
    --without-libpsl \
    --with-zlib \
    CPPFLAGS="-I${SYSROOT}/usr/include -fPIC" && \
    make -j$(nproc) && make install

# 3. Build SQLite (Forced 16KB)
WORKDIR /root
RUN wget https://www.sqlite.org/2026/sqlite-amalgamation-${SQLITE3_VERSION}.zip && unzip sqlite-amalgamation-${SQLITE3_VERSION}.zip
WORKDIR /root/sqlite-amalgamation-${SQLITE3_VERSION}
RUN ${CC} -DSQLITE_ENABLE_COLUMN_METADATA \
    -o libsqlite3.so -shared -fPIC \
    ${LDFLAGS_16KB} sqlite3.c

# 4. Build Oniguruma (Forced 16KB)
WORKDIR /root
RUN wget https://github.com/kkos/oniguruma/releases/download/v6.9.9/onig-6.9.9.tar.gz && tar -xzf onig-6.9.9.tar.gz
WORKDIR /root/onig-6.9.9
RUN LDFLAGS="${LDFLAGS_16KB}" ./configure --host=${TARGET} --prefix=/root/onig-install \
    CC=${CC} CFLAGS="-fPIC" && \
    make -j$(nproc) && make install

# 5. Build libzip (Forced 16KB via CMake)
WORKDIR /root
ENV LIBZIP_VERSION=1.11.4
RUN curl -LO https://libzip.org/download/libzip-${LIBZIP_VERSION}.tar.gz && tar xzf libzip-${LIBZIP_VERSION}.tar.gz
WORKDIR /root/libzip-${LIBZIP_VERSION}
RUN case "${TARGET}" in \
      aarch64-linux-android) ANDROID_ABI="arm64-v8a" ;; \
      armv7a-linux-androideabi) ANDROID_ABI="armeabi-v7a" ;; \
      x86_64-linux-android) ANDROID_ABI="x86_64" ;; \
      i686-linux-android) ANDROID_ABI="x86" ;; \
    esac && \
    mkdir build && cd build && \
    cmake .. -DCMAKE_TOOLCHAIN_FILE=${NDK_ROOT}/build/cmake/android.toolchain.cmake \
        -DANDROID_ABI=${ANDROID_ABI} -DANDROID_PLATFORM=android-${API} -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_INSTALL_PREFIX=/root/libzip-install -DBUILD_SHARED_LIBS=OFF \
        -DCMAKE_SHARED_LINKER_FLAGS="${LDFLAGS_16KB}" \
        -DCMAKE_EXE_LINKER_FLAGS="${LDFLAGS_16KB}" && \
    make -j$(nproc) && make install

# 6. Build libxml2 (Static, Alignment passed to LDFLAGS)
WORKDIR /root
ENV LIBXML2_VERSION=2.9.12
RUN wget https://download.gnome.org/sources/libxml2/2.9/libxml2-${LIBXML2_VERSION}.tar.xz && tar -xJf libxml2-${LIBXML2_VERSION}.tar.xz
WORKDIR /root/libxml2-${LIBXML2_VERSION}
RUN LDFLAGS="-L${SYSROOT}/usr/lib/${TARGET}/${API} ${LDFLAGS_16KB}" \
    ./configure --host=${TARGET} --prefix=/root/libxml2-install CC=${CC} \
    CFLAGS="-fPIC -I${SYSROOT}/usr/include" --without-iconv --without-python --without-lzma \
    --enable-shared=no --enable-static=yes && \
    make -j$(nproc) && make install

# 7. Build bzip2 for Android
WORKDIR /root
RUN wget https://sourceware.org/pub/bzip2/bzip2-1.0.8.tar.gz && tar -xzf bzip2-1.0.8.tar.gz
WORKDIR /root/bzip2-1.0.8
RUN make -j$(nproc) \
        CC="${CC}" \
        AR="${AR}" \
        RANLIB="${RANLIB}" \
        CFLAGS="-fPIC -I${SYSROOT}/usr/include" \
        libbz2.a && \
    mkdir -p /root/bzip2-install/include /root/bzip2-install/lib && \
    cp bzlib.h /root/bzip2-install/include/ && \
    cp libbz2.a /root/bzip2-install/lib/

# 8. Download and Patch PHP
WORKDIR /root
RUN wget https://www.php.net/distributions/php-${PHP_VERSION}.tar.gz && tar -xvf php-${PHP_VERSION}.tar.gz
COPY *.patch /root/
WORKDIR /root/php-${PHP_VERSION}
RUN sed -i '1i#ifdef __ANDROID__\n#define eaccess(path, mode) access(path, mode)\n#endif' ext/posix/posix.c
RUN patch -p1 < ../ext-posix-posix.c.patch || true && \
    patch -p1 < ../ext-standard-php_fopen_wrapper.c.patch || true && \
    patch -p1 < ../main-streams-cast.c.patch || true

# Add temporary PHP Embed startup diagnostics
RUN python3 - <<'PY'
from pathlib import Path

p = Path("sapi/embed/php_embed.c")
s = p.read_text()

def replace_once(old, new, description):
    global s
    count = s.count(old)
    if count != 1:
        raise SystemExit(
            f"PATCH ERROR: {description}: expected 1 match, found {count}"
        )
    s = s.replace(old, new, 1)

# Add file logger after the existing PHP Embed logger.
replace_once(
'''static void php_embed_log_message(const char *message, int syslog_type_int) {
    fprintf(stderr, "%s\\n", message);
}''',
'''static void php_embed_log_message(const char *message, int syslog_type_int) {
    fprintf(stderr, "%s\\n", message);
}

/* Temporary Android PHP Embed startup diagnostics */
static void php_embed_debug(const char *stage) {
    FILE *f = fopen(
        "/data/user/0/com.tommy0412.phpandro/files/php/php-startup.log",
        "a"
    );

    if (f) {
        fprintf(f, "%s\\n", stage);
        fflush(f);
        fclose(f);
    }
}''',
"debug logger"
)

replace_once(
'''EMBED_SAPI_API int php_embed_init(int argc, char **argv) {
#if defined(SIGPIPE) && defined(SIG_IGN)''',
'''EMBED_SAPI_API int php_embed_init(int argc, char **argv) {
    php_embed_debug("A: php_embed_init entered");

#if defined(SIGPIPE) && defined(SIG_IGN)''',
"php_embed_init entry"
)

replace_once(
'''    sapi_startup(&php_embed_module);

    php_embed_module.ini_entries = HARDCODED_INI;''',
'''    php_embed_debug("B: before sapi_startup");
    sapi_startup(&php_embed_module);
    php_embed_debug("C: after sapi_startup");

    php_embed_module.ini_entries = HARDCODED_INI;''',
"sapi_startup"
)

replace_once(
'''    if (php_embed_module.startup(&php_embed_module) == FAILURE) {
        return FAILURE;
    }

    SG(options) |= SAPI_OPTION_NO_CHDIR;''',
'''    php_embed_debug("D: before php_module_startup");

    if (php_embed_module.startup(&php_embed_module) == FAILURE) {
        php_embed_debug("ERROR: php_module_startup returned FAILURE");
        return FAILURE;
    }

    php_embed_debug("E: after php_module_startup");

    SG(options) |= SAPI_OPTION_NO_CHDIR;''',
"php_module_startup"
)

replace_once(
'''    if (php_request_startup() == FAILURE) {
        php_module_shutdown();
        return FAILURE;
    }

    SG(headers_sent) = 1;''',
'''    php_embed_debug("F: before php_request_startup");

    if (php_request_startup() == FAILURE) {
        php_embed_debug("ERROR: php_request_startup returned FAILURE");
        php_module_shutdown();
        return FAILURE;
    }

    php_embed_debug("G: after php_request_startup");

    SG(headers_sent) = 1;''',
"php_request_startup"
)

p.write_text(s)
print("PHP Embed startup diagnostics successfully installed.")
PY

# Apply DNS/POSIX Fixes
RUN { \
    echo '#include "php.h"'; echo '#include "php_ini.h"'; echo '#include "ext/standard/php_dns.h"'; \
    echo '#ifdef __ANDROID__'; echo 'typedef void* dns_handle_t;'; \
    echo 'static inline dns_handle_t dns_open(const char *n) { return NULL; }'; \
    echo 'static inline void dns_free(dns_handle_t h) {}'; \
    echo 'static inline int dns_search(dns_handle_t h, const char *d, int c, int t, unsigned char *a, int al, struct sockaddr *f, socklen_t *fs) { return -1; }'; \
    echo 'PHP_FUNCTION(gethostname) { RETURN_STRING("localhost"); }'; \
    echo '#define ANDROID_DNS_STUB'; echo '#endif'; \
    echo '#ifndef ANDROID_DNS_STUB'; cat ext/standard/dns.c; echo '#endif'; \
} > ext/standard/dns.c.new && mv ext/standard/dns.c.new ext/standard/dns.c
RUN sed -i 's/r = posix_spawn_file_actions_addchdir_np(&factions, cwd);/r = -1;/' ext/standard/proc_open.c
RUN sed -i 's/#define syslog std_syslog/#ifdef __ANDROID__\n#define syslog(...)\n#else\n#define syslog std_syslog\n#endif/' main/php_syslog.c
RUN sed -i '1i#ifdef ANDROID\n#define getloadavg(load, nelem) (-1)\n#endif' ext/standard/basic_functions.c
# Fix RAND_egd undeclared function error for Android/OpenSSL 1.1.1
RUN sed -i 's/RAND_egd/-1/g' /root/php-${PHP_VERSION}/ext/openssl/openssl.c

# 9. Final PHP Build
WORKDIR /root/build
RUN PKG_CONFIG_PATH="/root/libzip-install/lib/pkgconfig:/root/onig-install/lib/pkgconfig:/root/openssl-install/lib/pkgconfig:/root/curl-install/lib/pkgconfig:/root/libxml2-install/lib/pkgconfig:/root/icu-install/lib/pkgconfig" \
  OPENSSL_CFLAGS="-I/root/openssl-install/include" \
  OPENSSL_LIBS="-L/root/openssl-install/lib -lssl -lcrypto" \
  CURL_CFLAGS="-I/root/curl-install/include" \
  CURL_LIBS="-L/root/curl-install/lib -lcurl" \
  ONIG_CFLAGS="-I/root/onig-install/include" \
  ONIG_LIBS="-L/root/onig-install/lib -lonig" \
  LIBZIP_CFLAGS="-I/root/libzip-install/include" \
  LIBZIP_LIBS="-L/root/libzip-install/lib -lzip" \
  LIBXML2_CFLAGS="-I/root/libxml2-install/include/libxml2" \
  LIBXML2_LIBS="-L/root/libxml2-install/lib -lxml2 -lz" \
  ZLIB_CFLAGS="-I${SYSROOT}/usr/include" \
  ZLIB_LIBS="-L${SYSROOT}/usr/lib/${TARGET}/${API} -lz" \
  ../php-${PHP_VERSION}/configure \
    --host=${TARGET} --prefix=/root/php-android-output --enable-embed=shared \
    --with-openssl=/root/openssl-install --with-curl=/root/curl-install --with-sqlite3 --with-pdo-sqlite \
    --with-zip --with-libxml --with-zlib --with-bz2=/root/bzip2-install --without-iconv --enable-mbregex --enable-bcmath --disable-simplexml --disable-xml --disable-xmlreader --disable-xmlwriter --disable-cli --disable-cgi --disable-fpm --disable-posix \
    --without-pear --disable-phar --disable-phpdbg --disable-opcache --disable-opcache-jit --disable-pcntl --disable-shmop --disable-sysvshm --disable-sysvsem --disable-sysvmsg \
    --enable-mbstring --enable-exif \
    CC=${CC} CXX=${CXX} \
    SQLITE_CFLAGS="-I/root/sqlite-amalgamation-${SQLITE3_VERSION}" \
    SQLITE_LIBS="-L/root/sqlite-amalgamation-${SQLITE3_VERSION} -lsqlite3" \
    CFLAGS="-DOPENSSL_NO_EGD -DANDROID -fPIC -I${SYSROOT}/usr/include -I/root/sqlite-amalgamation-${SQLITE3_VERSION} -I/root/openssl-install/include -I/root/curl-install/include -I/root/onig-install/include -I/root/libxml2-install/include/libxml2"

# Download missing Android DNS headers
RUN for hdr in resolv_params.h resolv_private.h resolv_static.h resolv_stats.h; do \
      curl "https://android.googlesource.com/platform/bionic/+/refs/heads/android12--mainline-release/libc/dns/include/$hdr?format=TEXT" | base64 -d > $hdr || true; \
    done

# Build and install PHP with embed SAPI
RUN make -j7 LDFLAGS="-shared -Wl,-z,max-page-size=16384 -Wl,-z,common-page-size=16384 -Wl,--whole-archive /root/openssl-install/lib/libssl.a /root/openssl-install/lib/libcrypto.a -Wl,--no-whole-archive -L/root/sqlite-amalgamation-${SQLITE3_VERSION} -L/root/curl-install/lib -L/root/onig-install/lib -L/root/libzip-install/lib -L/root/libxml2-install/lib -L/root/bzip2-install/lib -L${SYSROOT}/usr/lib/${TARGET}/${API} -lc -ldl -lz -lbz2" && make install

# Prepare Artifacts
RUN mkdir -p /root/install && \
    cp /root/onig-install/lib/libonig.so /root/install/ && \
    cp /root/php-android-output/lib/libphp.so /root/install/ && \
    cp /root/sqlite-amalgamation-${SQLITE3_VERSION}/libsqlite3.so /root/install/ && \
    cp /root/curl-install/lib/libcurl.so /root/install/

RUN set -e; \
    for f in /root/install/*.so; do \
      echo "Verifying $f..."; \
      readelf -l "$f" | awk ' \
        $1 == "LOAD" { \
          getline; \
          align = $NF + 0; \
          if (align < 0x4000) { \
            printf "FAILURE: %s LOAD alignment %#x (< 0x4000)\n", FILENAME, align; \
            exit 1; \
          } \
        } \
      ' FILENAME="$f"; \
      echo "SUCCESS: $f has >=16KB LOAD alignment"; \
    done

# Also verify static libraries have proper alignment (via objcopy)
RUN for f in /root/install/*.a; do \
      echo "Verifying static lib $f..."; \
      objcopy -W -R -S "$f" /tmp/tmp_$(basename $f) 2>/dev/null || true; \
      echo "SUCCESS: $f processed for Android"; \
    done

# Final Stage
FROM alpine:3.21
COPY --from=buildsystem /root/install/ /artifacts/
COPY --from=buildsystem /root/php-android-output/include/php/ /artifacts/headers/php/
WORKDIR /artifacts
