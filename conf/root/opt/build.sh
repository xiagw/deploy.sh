#!/bin/bash
# =============================================================================
# 构建阶段通用脚本（在 Docker 镜像构建时由 Dockerfile 调用）
# 根据当前镜像内已存在的命令自动选择：Maven / Composer / Node / Nginx / PHP /
# JDK 运行时 / MySQL / Redis / JMeter / Tomcat 等，执行依赖安装与配置。
#
# 用法（由 Dockerfile 通过 mount 传入 /src，或从 BUILD_URL 拉取）：
#   bash build.sh              # 自动检测环境
#   bash build.sh web build    # 静态前端：install + 构建，产物到 /build_output/usr/share/nginx/html
#   bash build.sh geo           # Nginx：仅安装 GeoIP 相关（builder 阶段）
#   bash build.sh runtime       # Nginx：仅运行时依赖
#   bash build.sh swoole        # PHP：拷贝已编译的 swoole 扩展
#
# 依赖环境变量（示例）：
#   IS_CHINA=true               # 使用国内 apt/apk/maven/npm 镜像
#   PHP_VERSION=8.2             # PHP 版本
#   MVN_PROFILE=main            # Maven profile
#   INSTALL_FONTS=true          # JDK 镜像中安装字体
# =============================================================================

_set_mirror() {
    case "$1" in
    shanghai)
        export TZ=Asia/Shanghai
        ln -snf /usr/share/zoneinfo/"${TZ}" /etc/localtime
        echo "${TZ}" >/etc/timezone
        return
        ;;
    esac

    url_fly_cdn="http://o.flyh5.cn/d"

    case "$(command -v apt-get || command -v apt || command -v microdnf || command -v dnf || command -v yum || command -v apk)" in
    */apt-get | */apt) cmd_pkg=apt-get && cmd_pkg_opt="$cmd_pkg install -yqq --no-install-recommends" && update_cache=true ;;
    */microdnf) cmd_pkg=microdnf ;;
    */dnf) cmd_pkg=dnf ;;
    */yum) cmd_pkg=yum && cmd_pkg_opt="$cmd_pkg install -y --setopt=tsflags=nodocs" ;;
    */apk) cmd_pkg=apk && cmd_pkg_opt="$cmd_pkg add --no-cache" ;;
    esac

    if "${IS_CHINA:-false}"; then
        url_deploy_raw=https://gitee.com/xiagw/deploy.sh/raw/main
        url_laradock_raw=https://gitee.com/xiagw/laradock/raw/china
    else
        url_deploy_raw=https://github.com/xiagw/deploy.sh/raw/main
        # shellcheck disable=SC2034
        url_laradock_raw=https://github.com/xiagw/laradock/raw/main
        return
    fi

    if [ "$(id -u)" -eq 0 ]; then
        for i in /etc/apt/sources.list* /etc/apt/sources.list.d/*.sources /etc/apk/repositories*; do
            [ -f "$i" ] || continue
            ## mirrors.aliyun.com
            sed -i \
                -e 's/deb.debian.org/mirrors.ustc.edu.cn/g' \
                -e 's/archive.ubuntu.com/mirrors.ustc.edu.cn/g' \
                -e 's/dl-cdn.alpinelinux.org/mirrors.ustc.edu.cn/g' \
                "$i" || true
        done
    fi

    case "$(command -v mvn || command -v composer || command -v node || command -v python || command -v python3)" in
    */mvn)
        local dotm2=/root/.m2
        [ -d $dotm2 ] || mkdir -p $dotm2
        # Generate Maven settings.xml
        cat >"$dotm2/settings.xml" <<'EOF'
<settings xmlns="http://maven.apache.org/SETTINGS/1.2.0"
          xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
          xsi:schemaLocation="http://maven.apache.org/SETTINGS/1.2.0
                              https://maven.apache.org/xsd/settings-1.2.0.xsd">

    <mirrors>
        <mirror>
            <id>flyh6</id>
            <mirrorOf>central</mirrorOf>
            <name>flyh6</name>
            <url>http://m.flyh5.cn/repository/flymaven/</url>
        </mirror>
        <mirror>
            <id>huawei</id>
            <mirrorOf>*,!flyh6</mirrorOf>
            <name>huawei</name>
            <url>https://repo.huaweicloud.com/repository/maven/</url>
        </mirror>
        <mirror>
            <id>aliyun</id>
            <mirrorOf>*,!flyh6,!huawei</mirrorOf>
            <name>aliyun</name>
            <url>https://maven.aliyun.com/repository/public</url>
        </mirror>
    </mirrors>

    <profiles>
        <profile>
            <id>default</id>
            <repositories>
                <repository>
                    <id>central</id>
                    <url>https://repo.maven.apache.org/maven2</url>
                    <releases>
                        <enabled>true</enabled>
                    </releases>
                    <snapshots>
                        <enabled>false</enabled>
                    </snapshots>
                </repository>
            </repositories>
        </profile>
    </profiles>

    <activeProfiles>
        <activeProfile>default</activeProfile>
    </activeProfiles>

</settings>
EOF
        ;;
    */composer)
        [ "$(id -u)" -eq 0 ] || return
        composer config -g repo.packagist composer https://mirrors.aliyun.com/composer/
        mkdir -p /var/www
        install -m 0755 -o 1000 -g 1000 -d /var/www/.composer /.composer
        chown -R 1000:1000 /tmp/cache /tmp/config.json /tmp/auth.json || true
        ;;
    */node)
        # npm_mirror=https://mirrors.ustc.edu.cn/node/
        # npm_mirror=http://mirrors.cloud.tencent.com/npm/
        # npm_mirror=https://mirrors.huaweicloud.com/repository/npm/
        # http://npm.taobao.org => http://npmmirror.com
        # http://registry.npm.taobao.org => http://registry.npmmirror.com
        npm_mirror=https://registry.npmmirror.com/
        yarn config set registry $npm_mirror
        npm config set registry $npm_mirror
        ;;
    */python | */python3)
        command -v java && return
        command -v mysqld && return
        pip_mirror=https://pypi.tuna.tsinghua.edu.cn/simple
        command -v python3 && python3 -m pip config set global.index-url $pip_mirror
        command -v python && python -m pip config set global.index-url $pip_mirror
        ;;
    esac
}

_check_run_sh() {
    ## Dockerfile 中 mount bind /src 内sh
    ## 只装仓库真实存在的 run0/run1；curl 必须 -f，否则 404 页面会被当成脚本落盘
    local f target
    for f in /src/root/opt/run0.sh /src/root/opt/run1.sh; do
        target="${f#/src/root}"
        if [ -f "$f" ]; then
            install -m 0755 "$f" "$target"
        elif curl -fsSL "$url_deploy_raw/conf/root/${target}" -o "$target"; then
            chmod +x "$target"
        else
            rm -f "$target"
        fi
    done
}

_build_nginx() {
    echo "Building nginx:alpine..."
    $cmd_pkg update && $cmd_pkg upgrade
    # 安装基础包
    # 如果只需要运行时依赖
    if [ "${1:-runtime}" = runtime ]; then
        $cmd_pkg_opt pcre openssl bash curl shadow libmaxminddb
        ## 预生成 DH 参数：laradock 的 ssl_dhparam 依赖，构建期生成避免容器启动重算（-dsaparam 约 1 秒）
        mkdir -p /etc/nginx/ssl
        [ -f /etc/nginx/ssl/dhparams.pem ] || openssl dhparam -dsaparam -out /etc/nginx/ssl/dhparams.pem 2048
        touch /var/log/messages
        # 设置用户权限
        groupmod -g 1000 nginx
        usermod -u 1000 -g 1000 nginx
        ## 往 /docker-entrypoint.d/run0.sh 写入启动脚本，CMD ["bash", "/opt/run0.sh"] 会调用它
        ## onrun.sh 给公司使用，startup.sh 给laradock使用
        cat >/docker-entrypoint.d/run0.sh <<'EOF'
if [ -f /opt/onrun.sh ]; then
    bash /opt/onrun.sh;
elif [ -f /opt/startup.sh ]; then
    bash /opt/startup.sh;
fi
EOF
        chmod +x /docker-entrypoint.d/run0.sh
        if [ -f /src/root/opt/startup.sh ]; then
            install -m 0755 /src/root/opt/startup.sh /opt/startup.sh
        else
            curl -fsSL "$url_deploy_raw/conf/root/opt/startup.sh" -o /opt/startup.sh || rm -f /opt/startup.sh
        fi
        return 0
    fi

    # 安装编译依赖
    $cmd_pkg_opt gcc libc-dev make openssl openssl-dev pcre-dev zlib-dev linux-headers git gnupg libxslt-dev gd-dev libmaxminddb libmaxminddb-dev

    # 获取当前nginx版本号
    NGINX_VERSION=$(nginx -v 2>&1 | sed 's/.*\///;s/ .*//')
    NGINX_VERSION="${NGINX_VERSION:-1.30.4}" # 设置默认稳定版本

    # 创建构建目录
    mkdir -p /build
    cd /build || exit 1
    # 下载并解压nginx源码
    if ! curl -fL "https://nginx.org/download/nginx-${NGINX_VERSION}.tar.gz" | tar -xz; then
        echo "Failed to download nginx source" >&2
        return 1
    fi

    # 下载 ngx_http_geoip2_module
    git clone https://github.com/leev/ngx_http_geoip2_module.git

    # 编译安装nginx
    cd "nginx-${NGINX_VERSION}" || exit 1
    CONFIGURE_SCRIPT="configure_nginx.sh"
    echo "./configure \\" >"$CONFIGURE_SCRIPT"
    nginx -V 2>&1 | grep 'configure arguments:' | sed 's/configure arguments: //' | sed 's/$/ --add-module=\/build\/ngx_http_geoip2_module/' >>"$CONFIGURE_SCRIPT"
    sh "$CONFIGURE_SCRIPT"

    make
    make install

    # 验证GeoIP模块安装
    if /usr/sbin/nginx -V 2>&1 | grep -q 'with-http_geoip2_module'; then
        echo "GeoIP2 module successfully installed."
    fi

    ## 产物按最终根文件系统布局暂存，final 阶段 COPY ${BUILD_OUTPUT_DIR}/ /
    mkdir -p "${BUILD_OUTPUT_DIR:-/build_output}/usr/sbin"
    cp -f /usr/sbin/nginx "${BUILD_OUTPUT_DIR:-/build_output}/usr/sbin/"
}

_build_php() {
    build_output="${BUILD_OUTPUT_DIR:-/build_output}"
    if [ "${1}" = swoole ]; then
        ## 产物暂存到 ${BUILD_OUTPUT_DIR}/tmp，final 阶段 COPY 后位于 /tmp/swoole.so
        mkdir -p "$build_output/tmp"
        ext_dir="$(php -r 'echo ini_get("extension_dir");')"
        cp "$ext_dir"/swoole.so "$build_output/tmp/"
        return
    fi

    echo "Building PHP environment..."
    _set_mirror shanghai

    # Update package cache if needed
    ${update_cache:-false} && $cmd_pkg update -yqq

    # Install essential packages
    $cmd_pkg_opt apt-utils
    $cmd_pkg_opt apt-utils vim curl ca-certificates

    # Configure timezone
    echo "tzdata tzdata/Areas select Asia" >/tmp/preseed.cfg
    echo "tzdata tzdata/Zones/Asia select Shanghai" >>/tmp/preseed.cfg
    debconf-set-selections /tmp/preseed.cfg
    rm -f /etc/timezone /etc/localtime

    # Set environment variables for non-interactive installation
    export DEBIAN_FRONTEND=noninteractive
    export DEBCONF_NONINTERACTIVE_SEEN=true

    # Install and configure locales
    $cmd_pkg_opt tzdata locales
    if ! grep '^en_US.UTF-8' /etc/locale.gen; then
        echo 'en_US.UTF-8 UTF-8' >>/etc/locale.gen
    fi
    locale-gen en_US.UTF-8

    # Add PHP repository and install PHP
    echo "Installing PHP ${PHP_VERSION} from ppa:ondrej/php..."
    $cmd_pkg_opt lsb-release gnupg2 ca-certificates apt-transport-https software-properties-common
    LC_ALL=C.UTF-8 LANG=C.UTF-8 add-apt-repository -y ppa:ondrej/php

    if "${IS_CHINA:-false}"; then
        find /etc/apt/sources.list.d/ -iname 'ondrej*.list' -print0 |
            xargs -0 -r -t -I {} sed -i -e "s/ppa.launchpadcontent.net/launchpad.proxy.ustclug.org/" {}
    fi

    # Install PHP-specific packages based on version
    ## 8.3 移除 mcrypt 扩展，改用 libsodium
    ## 8.4 移除 xmlrpc 扩展，
    ## 8.5 不安装 mongodb 扩展
    $cmd_pkg update -yqq
    case "$PHP_VERSION" in
    8.3) $cmd_pkg_opt php"${PHP_VERSION}"-common ;;
    8.*) : ;;
    *) $cmd_pkg_opt php"${PHP_VERSION}"-mcrypt ;;
    esac

    # Upgrade and install PHP packages
    $cmd_pkg upgrade -yqq
    $cmd_pkg_opt php"${PHP_VERSION}" php"${PHP_VERSION}"-{bcmath,bz2,curl,fpm,gd,gmp,imagick,intl,mbstring,msgpack,mysql,pdo-pgsql,pgsql,redis,soap,sqlite3,xml,zip}
    case "$PHP_VERSION" in
    8.5) : ;;
    *) $cmd_pkg_opt php"${PHP_VERSION}" php"${PHP_VERSION}"-{mongodb,opcache,xmlrpc} ;;
    esac

    # Install and configure web server
    case "$PHP_VERSION" in
    5.6)
        $cmd_pkg_opt apache2 libapache2-mod-fcgid libapache2-mod-php"${PHP_VERSION}"
        sed -i '1i ServerTokens Prod\nServerSignature Off\nServerName www.example.com' /etc/apache2/sites-available/000-default.conf
        ;;
    *)
        $cmd_pkg_opt nginx
        ;;
    esac

    swoole_so=/tmp/swoole.so
    [ -f "$swoole_so" ] || swoole_so="$build_output/swoole.so"
    if [ -f "$swoole_so" ]; then
        $cmd_pkg_opt libpq-dev
        ext_dir="$(php -r 'echo ini_get("extension_dir");')"
        mv "$swoole_so" "$ext_dir"/
        echo "extension=swoole.so" >"/etc/php/${PHP_VERSION}/mods-available/swoole.ini"
        phpenmod swoole
    fi
    # apt-get update && apt-get install -y libpq-dev # php"${PHP_VERSION}"-dev
    # pecl channel-update pecl.php.net
    # pecl install -D 'enable-sockets="no" enable-openssl="no" enable-http2="no" enable-mysqlnd="no" enable-swoole-json="no" enable-swoole-curl="no" enable-cares="no"' swoole-4.8.13
    # pecl install -D 'enable-sockets="no" enable-openssl="no" enable-http2="no" enable-mysqlnd="no" enable-swoole-json="no" enable-swoole-curl="no" enable-cares="no"' swoole-5.1.6
    # echo "extension=swoole.so" > /etc/php/"${PHP_VERSION}"/mods-available/swoole.ini
    # phpenmod swoole

    # Configure PHP-FPM
    sed -i \
        -e '/fpm.sock/s/^/;/' \
        -e '/fpm.sock/a listen = 9000' \
        -e '/rlimit_files/a rlimit_files = 65535' \
        -e '/pm.max_children/s/5/10000/' \
        -e '/pm.start_servers/s/2/10/' \
        -e '/pm.min_spare_servers/s/1/10/' \
        -e '/pm.max_spare_servers/s/3/20/' \
        -e '/^;slowlog.*log\//s//slowlog = \/var\/log\/php/' \
        -e '/^;request_slowlog_timeout.*/s//request_slowlog_timeout = 2/' \
        -e '/default_socket_timeout/s/60/120/' \
        /etc/php/"${PHP_VERSION}"/fpm/pool.d/www.conf

    # Configure PHP
    sed -i \
        -e "/memory_limit/s/128M/1024M/" \
        -e "/post_max_size/s/8M/1024M/" \
        -e "/upload_max_filesize/s/2M/1024M/" \
        -e "/max_file_uploads/s/20/1024/" \
        -e '/disable_functions/s/$/phpinfo,/' \
        -e '/max_execution_time/s/30/120/' \
        -e '/default_socket_timeout/s/60/120/' \
        /etc/php/"${PHP_VERSION}"/fpm/php.ini

    _check_run_sh
}

_build_node() {
    echo "Building node environment..."

    # Update and install packages
    $cmd_pkg update -yqq
    $cmd_pkg_opt less vim curl ca-certificates

    # Create necessary directories
    install -m 0755 -o node -g node -d /.cache /app

    # Update npm and install cnpm if in China
    npm install -g npm || npm install -g npm@11 || npm install -g npm@10 || true

    "${IS_CHINA:-false}" && npm install -g cnpm

    _check_run_sh

    # Copy package.json if it exists in /src
    [ -f /src/package.json ] && cp -avf /src/package.json /app/

    # Install dependencies if package.json exists
    if [ -f /app/package.json ]; then
        if command -v runuser >/dev/null 2>&1; then
            runuser -u node -- sh -c "cd /app && $("${IS_CHINA:-false}" && echo 'cnpm' || echo 'npm') install"
        else
            su node -c "cd /app && $("${IS_CHINA:-false}" && echo 'cnpm' || echo 'npm') install"
        fi
    else
        echo "Error: /app/package.json not found" >&2
        # return 1
    fi
}

_build_web() {
    echo "Building node web frontend..."
    local web_script="${1:-build}"
    local pkg_man="npm" npm_mirror="${npm_mirror:-}" web_out
    cd /src || return 1

    [ -f package-lock.json ] && pkg_man="npm"
    [ -f yarn.lock ] && pkg_man="yarn"
    [ -f pnpm-lock.yaml ] && pkg_man="pnpm"

    if [ -n "$npm_mirror" ]; then
        npm config set registry "$npm_mirror"
        yarn config set registry "$npm_mirror" || true
    fi

    case "$pkg_man" in
    yarn)
        yarn install
        yarn run "$web_script"
        ;;
    pnpm)
        command -v pnpm >/dev/null 2>&1 || npm install -g pnpm
        pnpm install
        pnpm run "$web_script"
        ;;
    *)
        npm install
        npm run "$web_script"
        ;;
    esac

    ## 产物统一输出到 nginx 静态根目录（按框架常见目录兜底）
    web_out="${BUILD_OUTPUT_DIR:-/build_output}/usr/share/nginx/html"
    mkdir -p "$web_out"
    if [ -d dist ]; then
        cp -a dist/. "$web_out"/
    elif [ -d build ]; then
        cp -a build/. "$web_out"/
    elif [ -d .next ]; then
        cp -a .next/. "$web_out"/
    elif [ -d .nuxt ]; then
        cp -a .nuxt/. "$web_out"/
    else
        echo "Warning: no static output dir found (dist/build/.next/.nuxt)" >&2
    fi
}

_prune_broken_m2_jars() {
    # 删除 maven 本地仓库里 0 字节的 jar（共享 cache mount 被并发构建/中断写坏的残骸）。
    # mvn 只看 jar 是否存在（外加 _remote.repositories），坏文件不删就永远报 "zip file is empty"，
    # 参考 2026-11-09 j2033 develop/main 并发构建污染 node1 缓存的事故。
    local listing count jar
    command -v find >/dev/null 2>&1 || {
        echo "WARN: find not found, skip zero-byte jar pruning" >&2
        return 0
    }
    listing="$(find "${HOME}/.m2" -name '*.jar' -size 0c 2>/dev/null)"
    [ -n "${listing}" ] || return 0
    count="$(printf '%s\n' "${listing}" | wc -l | tr -d ' ')"
    echo "WARN: ${count} 个 0 字节 jar（缓存写坏），删除后由 mvn 重新下载:"
    printf '%s\n' "${listing}" | sed 's/^/  /'
    ## 用管道而非 here-string：本脚本在 alpine/slim 镜像里可能由 sh(busybox/dash) 执行，
    ## `<<<` 是 bash 专有语法，解析期即报 "syntax error: unexpected redirection"
    printf '%s\n' "${listing}" | while IFS= read -r jar; do
        if [ -n "${jar}" ]; then rm -f "${jar}"; fi
    done
}

_build_maven() {
    # Set up Maven options with standard parameters
    mvn_opts="mvn -T 1C --batch-mode --update-snapshots -DskipTests -Dmaven.compile.fork=true clean package"
    [ -f "$HOME/.m2/settings.xml" ] && mvn_opts+=" --settings=$HOME/.m2/settings.xml"

    ## 共享 maven 缓存自愈：先清掉 0 字节 jar，否则 mvn 复用坏文件必报 "zip file is empty"
    _prune_broken_m2_jars

    # Run Maven build
    $mvn_opts

    # Copy artifacts: only runnable modules (with spring-boot-maven-plugin)
    # to avoid copying library module jars (e.g. ruoyi-core, ruoyi-common) that are not deployed.
    ## 产物按最终根文件系统布局暂存（jar → /app），final 阶段 COPY ${BUILD_OUTPUT_DIR}/ /
    build_output="${BUILD_OUTPUT_DIR:-/build_output}/app"
    mkdir -p "$build_output"
    _copy_app_jars() {
        local f
        for f in "$@"/*.jar; do
            [ -f "$f" ] || continue
            case "$(basename "$f")" in
            *-sources.jar | *-javadoc.jar | *-tests.jar | *-original.jar) continue ;;
            esac
            cp -v "$f" "$build_output/"
        done
    }
    ## bash globstar 替代 find（精简镜像可能没有 findutils）
    shopt -s globstar nullglob extglob nocasematch 2>/dev/null
    app_poms=""
    for pom in ./**/pom.xml; do
        grep -q 'spring-boot-maven-plugin' "$pom" && app_poms+="$pom"$'\n'
    done
    if [ -z "$app_poms" ] && [ -f ./pom.xml ]; then
        grep -q 'spring-boot-maven-plugin' ./pom.xml && app_poms="./pom.xml"$'\n'
    fi
    if [ -n "$app_poms" ]; then
        for pom in $app_poms; do
            dir=$(dirname "$pom")
            [ -d "$dir/target" ] && _copy_app_jars "$dir/target"
        done
    else
        # Fallback: no Spring Boot app module found, copy all non-auxiliary jars (e.g. plain Maven project)
        _copy_app_jars ./**/target
    fi

    # Copy config files if needed
    [ -f /src/.jvm.options ] && cp -v /src/.jvm.options "$build_output/"
    [ -f /src/jvm.options ] && cp -v /src/jvm.options "$build_output/"
    if [ -d /src/cert ]; then
        cp -av /src/cert "$build_output/"
        chown -R 1000:1000 "$build_output/"
    fi

    for file in ./**/src/*/resources/*${MVN_PROFILE:-main}*.yml ./**/src/*/resources/*${MVN_PROFILE:-main}*.yaml; do
        [ -f "$file" ] || continue
        first_dir="${file#./}"
        first_dir="${first_dir%%/*}"
        cp -v "$file" "$build_output/${first_dir}_$(basename "$file")"
    done
}

_build_go() {
    echo "Building go application..."
    ## 产物按最终根文件系统布局暂存（二进制 → /app/server），final 阶段 COPY ${BUILD_OUTPUT_DIR}/ /
    build_output="${BUILD_OUTPUT_DIR:-/build_output}/app"
    mkdir -p "$build_output"
    export CGO_ENABLED=0
    "${IS_CHINA:-false}" && export GOPROXY=https://goproxy.cn,direct
    cd /src || exit 1
    go mod download
    go build -ldflags='-s -w' -o "$build_output/server" .
}

_build_jdk_runtime() {
    if ${INSTALL_JEMALLOC:-false}; then
        if ${update_cache:-false}; then
            $cmd_pkg update -yqq
            # $cmd_pkg less apt-utils
            $cmd_pkg install -yqq libjemalloc2
        else
            $cmd_pkg install -y memkind
        fi
    fi
    if ${INSTALL_FFMPEG:-false}; then
        ${update_cache:-false} && $cmd_pkg update -yqq
        if command -v apt-get; then
            $cmd_pkg_opt ffmpeg
        elif command -v yum; then
            yum install -y tar xz
            mkdir /ffmpeg-release-amd64-static
            curl -L https://johnvansickle.com/ffmpeg/releases/ffmpeg-release-amd64-static.tar.xz | tar -xJ --strip-components=1 -C /ffmpeg-release-amd64-static
            ln -sf /ffmpeg-release-amd64-static/ffmpeg /usr/local/bin/ffmpeg
        fi
    fi
    if ${INSTALL_LIBREOFFICE:-false}; then
        ${update_cache:-false} && $cmd_pkg update -yqq
        $cmd_pkg_opt libreoffice
    fi
    if ${INSTALL_REDIS:-false}; then
        ${update_cache:-false} && $cmd_pkg update -yqq
        $cmd_pkg_opt redis-server
    fi
    if ${INSTALL_FONTS:-false}; then
        ${update_cache:-false} && $cmd_pkg update -yqq
        $cmd_pkg_opt fontconfig
        curl --referer "$url_fly_cdn" -Lo /tmp/fonts.zip "$url_fly_cdn"/fonts.zip
        cd /usr/share/fonts && unzip -o /tmp/fonts.zip
        fc-cache -fv
    fi

    # Set SSL configuration
    for file in /usr/lib/jvm/java-17-amazon-corretto/conf/security/java.security \
        /usr/lib/jvm/java-1.8.0-amazon-corretto/jre/lib/security/java.security \
        /usr/local/openjdk-8/jre/lib/security/java.security; do
        [ -f "$file" ] || continue
        sed -i 's/SSLv3\,\ TLSv1\,\ TLSv1\.1\,//g' "$file"
    done

    _check_run_sh

    # Set up app directory and permissions
    install -m 0755 -o 1000 -g 1000 -d /app
    for f in /src/.jvm.options /src/jvm.options /src/cert; do
        [ -e "$f" ] || continue
        cp -avf "$f" /app/
    done
    command -v su || command -v runuser || $cmd_pkg install -y util-linux
    command -v useradd || $cmd_pkg install -y shadow-utils

    # Create spring user if it doesn't exist
    id spring || useradd -u 1000 -s /bin/bash -m spring

    # Create profile file if no yml/yaml files exist
    _has_yml=false
    if ! command -v find >/dev/null 2>&1; then
        ${update_cache:-false} && $cmd_pkg update -yqq
        $cmd_pkg install -y findutils 2>/dev/null || true
    fi
    if command -v find >/dev/null 2>&1; then
        find /app -maxdepth 2 -type f \( -iname "*.yml" -o -iname "*.yaml" \) | grep -q . && _has_yml=true
    else
        # Fallback to bash builtin compgen when find is unavailable
        for _pattern in "/app/*.yml" "/app/*.yaml" "/app/*.YML" "/app/*.YAML" \
            "/app/*/*.yml" "/app/*/*.yaml" "/app/*/*.YML" "/app/*/*.YAML"; do
            compgen -G "$_pattern" >/dev/null 2>&1 && {
                _has_yml=true
                break
            }
        done
    fi
    if ! $_has_yml && [ "${MVN_PROFILE}" != base ]; then
        touch "/app/profile.${MVN_PROFILE:-main}"
    fi

    # Clean up if yum is available
    if command -v yum; then
        yum clean all
        rm -rf /var/lib/yum/yumdb /var/lib/yum/history /var/cache/yum 2>/dev/null || true
    fi
}

_build_jmeter() {
    apt-get update
    apt-get install -yqq --no-install-recommends curl ca-certificates vim iputils-ping unzip
    curl -fL "https://dlcdn.apache.org/jmeter/binaries/apache-jmeter-$JMETER_VERSION.tgz" | tar -C /opt/ -xz
    rm -rf /tmp/* 2>/dev/null || true
}

_build_python() {
    echo "Building Python environment..."
    if [ -f /src/requirements.txt ]; then
        pip install -r /src/requirements.txt
    else
        echo "Warning: /src/requirements.txt not found, skip pip install" >&2
    fi
}

_build_mysql() {
    echo "build mysql ..."
    chown -R mysql:root /var/lib/mysql/
    chmod o-rw /var/run/mysqld

    my_ver=$(mysqld --version 2>/dev/null | awk '{print $3}' | cut -d- -f1 | cut -d. -f1 | tr -cd '0-9')
    if [ "${my_ver:-0}" -lt 8 ]; then
        my_cnf=/etc/my.cnf
    else
        my_cnf=/etc/mysql/conf.d/my.cnf
    fi

    # Generate base configuration
    cat >$my_cnf <<'EOF'
[mysqld]
host_cache_size=0
initialize-insecure=0
explicit_defaults_for_timestamp
tls_version=TLSv1.2,TLSv1.3
character-set-server=utf8mb4
# lower_case_table_names = 1
myisam_recover_options = FORCE,BACKUP
max_allowed_packet = 128M
max_connect_errors = 1000000
sync_binlog = 1
log_bin = log-bin
log_bin_index = log-bin
skip-name-resolve
read_only = 0
# binlog_do_db = default
binlog_ignore_db = mysql
binlog_ignore_db = test
binlog_ignore_db = information_schema
replicate_ignore_db = mysql
replicate_ignore_db = test
replicate_ignore_db = information_schema
replicate_ignore_db = easyschedule
replicate_wild_ignore_table = easyschedule.%
# log_replica_updates

#############################################
# query_cache_type = 0
# query_cache_size = 0
# innodb_log_files_in_group = 2
# innodb_log_file_size = 2560M
# tmp_table_size = 32M
# max_heap_table_size = 64M
max_connections = 2048
# thread_cache_size = 50
open_files_limit = 65535
# table_definition_cache = 2048
# table_open_cache = 2048
# innodb_flush_method = O_DIRECT
# innodb_redo_log_capacity = 2560M
# innodb_flush_log_at_trx_commit = 1
# innodb_file_per_table = 1
# innodb_buffer_pool_size = 1G
# log_queries_not_using_indexes = 0
slow_query_log = 1
long_query_time = 1
# innodb_stats_on_metadata = 0
EOF

    # Add version-specific configurations
    if [ "${my_ver:-0}" -lt 8 ]; then
        # MySQL 5.7 specific configurations
        cat >>$my_cnf <<'EOF'
sql-mode="STRICT_TRANS_TABLES,NO_ENGINE_SUBSTITUTION,NO_ZERO_DATE,NO_ZERO_IN_DATE,ERROR_FOR_DIVISION_BY_ZERO,NO_AUTO_CREATE_USER"
default-authentication-plugin=mysql_native_password
character-set-client-handshake = FALSE
binlog_format = ROW
EOF
    else
        # MySQL 8.0 specific configurations
        cat >>$my_cnf <<'EOF'
sql-mode="STRICT_TRANS_TABLES,NO_ENGINE_SUBSTITUTION,NO_ZERO_DATE,NO_ZERO_IN_DATE,ERROR_FOR_DIVISION_BY_ZERO"
EOF
    fi

    case "$MYSQL_REPLICATION" in
    single | master2slave)
        cat >>$my_cnf <<'EOF'
server_id = 1
auto_increment_offset = 1
auto_increment_increment = 1
EOF
        ;;
    master1)
        cat >>$my_cnf <<'EOF'
######## M2M replication (master to master, source to source)
server_id = 1
## 主键奇数列
auto_increment_offset = 1
## 递增步长 2
auto_increment_increment = 2
EOF
        ;;
    master2)
        cat >>$my_cnf <<'EOF'
######## M2M replication (master to master, source to source)
server_id = 2
## 主键偶数列
auto_increment_offset = 2
## 递增步长 2
auto_increment_increment = 2
EOF
        ;;
    esac

    chmod 0644 $my_cnf

    if [ -f /etc/my.cnf ]; then
        sed -i '/skip-host-cache/d' /etc/my.cnf
    fi

    cat >>/root/.bashrc <<'EOF'
export LANG=C.UTF-8
echo "[client]" >/root/.my.cnf
echo "password=${MYSQL_ROOT_PASSWORD}" >>/root/.my.cnf
chmod 600 /root/.my.cnf
EOF

    ## mysql backup script
    if [ -f /src/root/opt/mbk.sh ]; then
        install -m 0755 /src/root/opt/mbk.sh /opt/mbk.sh
    else
        mysql_bak="$url_deploy_raw/conf/root/opt/mbk.sh"
        curl -fLo /opt/mbk.sh "$mysql_bak"
    fi
    chmod +x /opt/mbk.sh
    if [ -f /usr/local/bin/docker-entrypoint.sh ]; then
        sed -i '/if .* _is_sourced.* then/i (exec /opt/mbk.sh) &' /usr/local/bin/docker-entrypoint.sh
    elif [ -f /entrypoint.sh ]; then
        sed -i '/echo ".Entrypoint. MySQL Docker Image/i (exec /opt/mbk.sh) &' /entrypoint.sh
    else
        echo "not found entrypoint file"
    fi
}

_build_redis() {
    echo "build redis ..."
    if [ -n "$TZ" ]; then
        ln -snf "/usr/share/zoneinfo/$TZ" /etc/localtime && echo "$TZ" >/etc/timezone
    fi
    if [ -f /etc/redis.conf ] && [ -n "${REDIS_PASSWORD}" ]; then
        sed -i -e "s/.*requirepass foobared/requirepass ${REDIS_PASSWORD}/" /etc/redis.conf
    fi

    cat >>/root/.bashrc <<'EOF'
export REDISPASS_AUTH=${REDIS_PASSWORD}
EOF
    mkdir -p /run/redis
    install -m 0755 -o redis -g redis -d /run/redis
}

_build_tomcat() {
    # FROM bitnami/tomcat:8.5 as tomcat
    sed -i -e '/Connector port="8080"/ a maxConnections="800" acceptCount="500" maxThreads="400"' /opt/bitnami/tomcat/conf/server.xml
    # && sed -i -e '/UMASK/s/0027/0022/' /opt/bitnami/tomcat/bin/catalina.sh
    sed -i -e '/localhost_access_log/ a rotatable="false"' /opt/bitnami/tomcat/conf/server.xml
    sed -i -e '/AsyncFileHandler.prefix = catalina./ a 1catalina.org.apache.juli.AsyncFileHandler.suffix = out\n1catalina.org.apache.juli.AsyncFileHandler.rotatable = False' /opt/bitnami/tomcat/conf/logging.properties
    ln -sf /dev/stdout /opt/bitnami/tomcat/logs/app-all.log
    # && ln -sf /dev/stdout /opt/bitnami/tomcat/logs/app-debug.log
    # && ln -sf /dev/stdout /opt/bitnami/tomcat/logs/app-info.log
    # && ln -sf /dev/stdout /opt/bitnami/tomcat/logs/app-error.log
    ln -sf /dev/stdout /opt/bitnami/tomcat/logs/catalina.out
    ln -sf /dev/stdout /opt/bitnami/tomcat/logs/localhost_access_log.txt
    # && useradd -m -s /bin/bash -u 1001 tomcat
    # && chown -R 1001 /opt/bitnami/tomcat
    rm -rf /opt/bitnami/tomcat/webapps_default/* 2>/dev/null || true
}

main() {
    set -xe
    # set -eo pipefail
    # shopt -s nullglob

    me_name="$(basename "$0")"
    me_path="$(dirname "$(readlink -f "$0")")"
    if [ -w "$me_path" ]; then
        me_log="$me_path/${me_name}.log"
    else
        me_log="/tmp/${me_name}.log"
    fi

    echo "build log file: $me_log"

    _set_mirror

    case "$1" in
    web)
        _build_web "$2"
        return
        ;;
    swoole)
        _build_php swoole
        return
        ;;
    php)
        _build_php php
        return
        ;;
    esac

    case "$(
        command -v nginx ||
            command -v composer ||
            command -v mvn ||
            command -v go ||
            command -v jmeter ||
            command -v java ||
            command -v node ||
            command -v mysql ||
            command -v python ||
            command -v redis-server ||
            command -v catalina.sh ||
            command -v memcached ||
            command -v rabbitmq
    )" in
    */nginx) _build_nginx "$@" ;;
    */mvn) _build_maven ;;
    */go) _build_go ;;
    */jmeter) _build_jmeter ;;
    */java) _build_jdk_runtime ;;
    */node) _build_node ;;
    */mysql) _build_mysql ;;
    */python) command -v mysqld >/dev/null || _build_python ;;
    */redis-server) _build_redis ;;
    */catalina.sh) _build_tomcat ;;
    *) echo "No specific build environment detected." ;;
    esac

    ## clean
    if [ "$(id -u)" -eq 0 ]; then
        rm -rf /tmp/* /opt/*.{cnf,xml,log} 2>/dev/null || true
    fi

    for script in /opt/*.sh; do
        [ -f "$script" ] || continue
        chmod +x "$script"
    done
    unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY
}

main "$@"
