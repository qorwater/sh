#!/bin/bash
# ============================================================
#  一键安装脚本 v2.0
#  组件: Redis / MySQL / Java / Nginx
#  支持: Ubuntu 18/20/22/24、CentOS 7、CentOS Stream 9/10
#  MySQL / Java 采用压缩包方式安装
# ============================================================

set -e

# ────────────────────────────────────────────────────────────
# 颜色输出
# ────────────────────────────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

info()    { echo -e "${CYAN}[INFO]${NC}  $*"; }
success() { echo -e "${GREEN}[OK]${NC}    $*"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $*"; }
error()   { echo -e "${RED}[ERROR]${NC} $*"; exit 1; }

# ────────────────────────────────────────────────────────────
# 检测操作系统（细化到大版本号）
#   OS        → ubuntu / centos / ...
#   OS_VER    → 完整版本字符串，如 22.04 / 7 / 10
#   OS_MAJOR  → 主版本号整数，如 22 / 7 / 10
#   PKG_MGR   → apt / yum / dnf
# ────────────────────────────────────────────────────────────
detect_os() {
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        OS="${ID,,}"          # 转小写
        OS_VER="$VERSION_ID"
    elif [ -f /etc/redhat-release ]; then
        OS="centos"
        OS_VER=$(grep -oP '\d+' /etc/redhat-release | head -1)
    else
        error "无法识别操作系统，脚本仅支持 Ubuntu / CentOS"
    fi

    # CentOS Stream 的 ID 可能是 centos 或 centos-stream
    [[ "$OS" == "centos-stream" ]] && OS="centos"

    OS_MAJOR=$(echo "$OS_VER" | cut -d. -f1)

    # 确定包管理器
    case $OS in
        ubuntu|debian)
            PKG_MGR="apt" ;;
        centos|rhel|rocky|almalinux|fedora)
            if [ "$OS_MAJOR" -ge 8 ] 2>/dev/null; then
                PKG_MGR="dnf"
            else
                PKG_MGR="yum"
            fi
            ;;
        *)
            error "不支持的操作系统: $OS $OS_VER" ;;
    esac

    info "检测到系统: $OS $OS_VER  (主版本: $OS_MAJOR, 包管理器: $PKG_MGR)"
}

# ────────────────────────────────────────────────────────────
# 包管理封装
# ────────────────────────────────────────────────────────────
pkg_update() {
    case $PKG_MGR in
        apt) apt-get update -y ;;
        yum) yum makecache -y ;;
        dnf) dnf makecache -y ;;
    esac
}

pkg_install() {
    case $PKG_MGR in
        apt) apt-get install -y "$@" ;;
        yum) yum install -y "$@" ;;
        dnf) dnf install -y "$@" ;;
    esac
}

# CentOS 7：启用 EPEL（gcc、GeoIP 等在 EPEL 里）
enable_epel_centos7() {
    if [ "$OS" = "centos" ] && [ "$OS_MAJOR" -eq 7 ]; then
        if ! rpm -q epel-release &>/dev/null; then
            yum install -y epel-release
            info "已启用 EPEL 仓库"
        fi
    fi
}

# CentOS Stream 9/10：启用 CRB（部分 -devel 包在 CRB 里）
enable_crb() {
    if [ "$OS" = "centos" ] && [ "$OS_MAJOR" -ge 9 ]; then
        dnf config-manager --set-enabled crb 2>/dev/null || \
        dnf config-manager --set-enabled powertools 2>/dev/null || true
        info "已启用 CRB 仓库"
    fi
}

# ────────────────────────────────────────────────────────────
# 检查 root
# ────────────────────────────────────────────────────────────
check_root() {
    [ "$(id -u)" -eq 0 ] || error "请使用 root 或 sudo 运行此脚本"
}

# ────────────────────────────────────────────────────────────
# 下载工具（带重试）
# ────────────────────────────────────────────────────────────
download_file() {
    local url="$1" dest="$2"
    info "下载: $url"
    if command -v wget &>/dev/null; then
        wget -c --tries=3 --timeout=60 -O "$dest" "$url" || error "下载失败: $url"
    elif command -v curl &>/dev/null; then
        curl -L --retry 3 --connect-timeout 60 -o "$dest" "$url" || error "下载失败: $url"
    else
        pkg_install wget
        wget -c --tries=3 --timeout=60 -O "$dest" "$url" || error "下载失败: $url"
    fi
}

# ============================================================
#  回滚框架
#  用法：
#    rollback_register <描述> <回滚命令>   在安装开始时注册清理动作
#    rollback_execute                      安装失败时执行所有已注册的回滚
#    rollback_clear                        安装成功时清空注册列表
# ============================================================

# 全局回滚栈（数组，LIFO 顺序执行）
ROLLBACK_STACK=()

rollback_register() {
    local desc="$1"
    local cmd="$2"
    ROLLBACK_STACK+=("${desc}||${cmd}")
    info "[回滚注册] $desc"
}

rollback_execute() {
    if [ ${#ROLLBACK_STACK[@]} -eq 0 ]; then return; fi
    echo ""
    echo -e "${RED}══════════════════════════════════════${NC}"
    echo -e "${RED}  安装失败，开始自动回滚...${NC}"
    echo -e "${RED}══════════════════════════════════════${NC}"
    # 倒序执行（后注册先回滚）
    local i
    for (( i=${#ROLLBACK_STACK[@]}-1; i>=0; i-- )); do
        local entry="${ROLLBACK_STACK[$i]}"
        local desc="${entry%%||*}"
        local cmd="${entry##*||}"
        warn "回滚: $desc"
        eval "$cmd" 2>/dev/null || warn "  回滚命令执行失败（已忽略）: $cmd"
    done
    ROLLBACK_STACK=()
    echo -e "${RED}══════════════════════════════════════${NC}"
    echo -e "${RED}  回滚完成，系统已恢复到安装前状态${NC}"
    echo -e "${RED}══════════════════════════════════════${NC}"
}

rollback_clear() {
    ROLLBACK_STACK=()
}

# 安装失败时的统一错误处理（替代 error 函数在安装函数中的用法）
install_error() {
    echo -e "${RED}[ERROR]${NC} $*"
    rollback_execute
    return 1
}

# ============================================================
#  自定义下载地址
#  每个组件都可以选择：
#    a) 官方默认地址
#    b) 自定义 URL（适合内网镜像、私有仓库）
#    c) 本地文件路径（已下载好的包）
# ============================================================
ask_download_source() {
    local component="$1"     # 组件名，如 Redis / MySQL
    local default_url="$2"   # 默认官方 URL
    local dest_file="$3"     # 目标保存路径

    echo ""
    echo -e "  ${CYAN}[$component 下载来源]${NC}"
    echo "    1) 官方地址（默认）"
    echo "       $default_url"
    echo "    2) 自定义 URL（内网镜像/代理）"
    echo "    3) 本地文件（已下载好的包）"
    read -rp "  请选择 [1-3，直接回车=1]: " _src_choice
    _src_choice="${_src_choice:-1}"

    case $_src_choice in
        1)
            download_file "$default_url" "$dest_file"
            ;;
        2)
            read -rp "  请输入自定义 URL: " _custom_url
            [ -z "$_custom_url" ] && install_error "URL 不能为空" && return 1
            download_file "$_custom_url" "$dest_file"
            ;;
        3)
            read -rp "  请输入本地文件完整路径: " _local_path
            [ -f "$_local_path" ] || { install_error "文件不存在: $_local_path"; return 1; }
            info "使用本地文件: $_local_path"
            cp "$_local_path" "$dest_file"
            ;;
        *)
            download_file "$default_url" "$dest_file"
            ;;
    esac
}

# ============================================================
#   ██████╗ ███████╗██████╗ ██╗███████╗
#   ██╔══██╗██╔════╝██╔══██╗██║██╔════╝
#   ██████╔╝█████╗  ██║  ██║██║███████╗
#   ██╔══██╗██╔══╝  ██║  ██║██║╚════██║
#   ██║  ██║███████╗██████╔╝██║███████║
# ============================================================
install_redis() {
    echo ""
    echo -e "${BLUE}==============================${NC}"
    echo -e "${BLUE}  安装 Redis（源码编译）${NC}"
    echo -e "${BLUE}==============================${NC}"

    echo "请选择 Redis 版本:"
    echo "  1) Redis 7.2.4 (推荐)"
    echo "  2) Redis 7.0.15"
    echo "  3) Redis 6.2.14"
    echo "  4) Redis 6.0.20"
    echo "  5) 自定义版本"
    read -rp "请输入选项 [1-5]: " redis_choice

    case $redis_choice in
        1) REDIS_VER="7.2.4"  ;;
        2) REDIS_VER="7.0.15" ;;
        3) REDIS_VER="6.2.14" ;;
        4) REDIS_VER="6.0.20" ;;
        5) read -rp "请输入 Redis 版本号 (如 7.2.4): " REDIS_VER ;;
        *) REDIS_VER="7.2.4"  ;;
    esac

    info "将安装 Redis $REDIS_VER"

    # ── 回滚：清理安装产物 ──
    rollback_clear
    rollback_register "停止 Redis 服务"      "systemctl stop redis 2>/dev/null || true"
    rollback_register "禁用 Redis 服务"      "systemctl disable redis 2>/dev/null || true"
    rollback_register "删除 systemd 服务文件" "rm -f /etc/systemd/system/redis.service; systemctl daemon-reload"
    rollback_register "删除程序目录"          "rm -rf /usr/local/redis"
    rollback_register "删除配置和数据"        "rm -rf /etc/redis /var/lib/redis /var/log/redis"
    rollback_register "清理 PATH 配置"        "sed -i '/\/usr\/local\/redis\/bin/d' /etc/profile"

    # 捕获安装过程中任何错误并触发回滚
    trap 'install_error "Redis 安装过程中发生错误"; trap - ERR RETURN' ERR

    pkg_update
    pkg_install gcc make tcl wget

    local TMP_DIR="/tmp/redis_install"
    mkdir -p "$TMP_DIR"
    local REDIS_TAR="redis-${REDIS_VER}.tar.gz"
    local REDIS_DEFAULT_URL="https://download.redis.io/releases/${REDIS_TAR}"

    # ── 自定义下载地址 ──
    ask_download_source "Redis $REDIS_VER" "$REDIS_DEFAULT_URL" "$TMP_DIR/$REDIS_TAR"

    info "编译 Redis..."
    cd "$TMP_DIR"
    tar xzf "$REDIS_TAR" || { install_error "解压失败，包可能损坏"; return 1; }
    cd "redis-${REDIS_VER}"
    make -j"$(nproc)" || { install_error "编译失败"; return 1; }
    make install PREFIX=/usr/local/redis || { install_error "安装失败"; return 1; }

    local REDIS_CONF_DIR="/etc/redis"
    local REDIS_DATA_DIR="/var/lib/redis"
    local REDIS_LOG_DIR="/var/log/redis"
    mkdir -p "$REDIS_CONF_DIR" "$REDIS_DATA_DIR" "$REDIS_LOG_DIR"

    cp redis.conf "$REDIS_CONF_DIR/redis.conf"

    # ── 守护进程配置 ──
    # daemonize yes：让 redis-server 自身 fork 到后台
    # supervised systemd：在 systemd 管理下上报启动状态，与 Type=notify 配合
    sed -i "s|^daemonize no|daemonize yes|"                              "$REDIS_CONF_DIR/redis.conf"
    sed -i "s|^supervised no|supervised systemd|"                        "$REDIS_CONF_DIR/redis.conf"
    sed -i "s|^logfile \"\"|logfile $REDIS_LOG_DIR/redis.log|"           "$REDIS_CONF_DIR/redis.conf"
    sed -i "s|^dir \./|dir $REDIS_DATA_DIR/|"                           "$REDIS_CONF_DIR/redis.conf"
    sed -i "s|^# bind 127.0.0.1 -::1|bind 127.0.0.1|"                  "$REDIS_CONF_DIR/redis.conf"
    sed -i "s|^bind 127.0.0.1 -::1|bind 127.0.0.1|"                    "$REDIS_CONF_DIR/redis.conf"

    # 可选密码
    read -rp "是否设置 Redis 密码? [y/N]: " set_pwd
    if [[ "$set_pwd" =~ ^[Yy]$ ]]; then
        read -rsp "请输入 Redis 密码: " redis_password; echo ""
        sed -i "s|^# requirepass foobared|requirepass $redis_password|"  "$REDIS_CONF_DIR/redis.conf"
    fi

    # ── systemd 服务 ──
    # Type=notify 配合 supervised systemd，systemd 正确感知启动完成
    cat > /etc/systemd/system/redis.service <<EOF
[Unit]
Description=Redis In-Memory Data Store $REDIS_VER
After=network.target

[Service]
Type=notify
ExecStart=/usr/local/redis/bin/redis-server /etc/redis/redis.conf
ExecStop=/usr/local/redis/bin/redis-cli shutdown
Restart=always
RestartSec=5
User=root
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF

    grep -q '/usr/local/redis/bin' /etc/profile || \
        echo 'export PATH=$PATH:/usr/local/redis/bin' >> /etc/profile

    systemctl daemon-reload
    systemctl enable redis
    systemctl restart redis

    cd / && rm -rf "$TMP_DIR"
    trap - ERR   # 清除 trap，安装成功
    rollback_clear
    success "Redis $REDIS_VER 安装完成！"
    echo -e "  配置文件: ${YELLOW}/etc/redis/redis.conf${NC}"
    echo -e "  数据目录: ${YELLOW}$REDIS_DATA_DIR${NC}"
    echo -e "  日志文件: ${YELLOW}$REDIS_LOG_DIR/redis.log${NC}"
    /usr/local/redis/bin/redis-server --version
}

# ============================================================
#   ███╗   ███╗██╗   ██╗███████╗ ██████╗ ██╗
#   ████╗ ████║╚██╗ ██╔╝██╔════╝██╔═══██╗██║
#   ██╔████╔██║ ╚████╔╝ ███████╗██║   ██║██║
#   ██║╚██╔╝██║  ╚██╔╝  ╚════██║██║▄▄ ██║██║
#   ██║ ╚═╝ ██║   ██║   ███████║╚██████╔╝███████╗
# ============================================================
install_mysql() {
    echo ""
    echo -e "${BLUE}==============================${NC}"
    echo -e "${BLUE}  安装 MySQL（二进制压缩包）${NC}"
    echo -e "${BLUE}==============================${NC}"

    echo "请选择 MySQL 版本:"
    echo "  1) MySQL 8.0.36 (推荐)"
    echo "  2) MySQL 8.0.33"
    echo "  3) MySQL 5.7.44"
    echo "  4) MySQL 5.7.42"
    echo "  5) 自定义版本"
    read -rp "请输入选项 [1-5]: " mysql_choice

    case $mysql_choice in
        1) MYSQL_VER="8.0.36" ;;
        2) MYSQL_VER="8.0.33" ;;
        3) MYSQL_VER="5.7.44" ;;
        4) MYSQL_VER="5.7.42" ;;
        5) read -rp "请输入 MySQL 版本号 (如 8.0.36): " MYSQL_VER ;;
        *) MYSQL_VER="8.0.36" ;;
    esac

    local MYSQL_MAJOR; MYSQL_MAJOR=$(echo "$MYSQL_VER" | cut -d. -f1-2)  # 5.7 / 8.0
    info "将安装 MySQL $MYSQL_VER (主版本: $MYSQL_MAJOR)"

    local MYSQL_INSTALL_DIR="/usr/local/mysql"
    local MYSQL_DATA_DIR="/data/mysql"
    local MYSQL_LOG_DIR="/var/log/mysql"
    local MYSQL_TMP="/tmp/mysql_install"
    mkdir -p "$MYSQL_TMP"

    # ── 架构 ──
    local ARCH; ARCH=$(uname -m)
    local MYSQL_ARCH="x86_64"
    [ "$ARCH" = "aarch64" ] && MYSQL_ARCH="aarch64"

    # ── 压缩包名 & URL ──────────────────────────────────────────
    # 5.7：glibc2.12，.tar.gz
    # 8.0：glibc2.17，.tar.xz
    local MYSQL_PKG MYSQL_URL
    if [[ "$MYSQL_MAJOR" == "5.7" ]]; then
        MYSQL_PKG="mysql-${MYSQL_VER}-linux-glibc2.12-${MYSQL_ARCH}.tar.gz"
        MYSQL_URL="https://dev.mysql.com/get/Downloads/MySQL-5.7/${MYSQL_PKG}"
    else
        MYSQL_PKG="mysql-${MYSQL_VER}-linux-glibc2.17-${MYSQL_ARCH}.tar.xz"
        MYSQL_URL="https://dev.mysql.com/get/Downloads/MySQL-8.0/${MYSQL_PKG}"
    fi

    # ── 回滚：清理安装产物 ──
    rollback_clear
    rollback_register "停止 MySQL 服务"      "systemctl stop mysqld 2>/dev/null || true"
    rollback_register "禁用 MySQL 服务"      "systemctl disable mysqld 2>/dev/null || true"
    rollback_register "删除 systemd 服务"    "rm -f /etc/systemd/system/mysqld.service; systemctl daemon-reload"
    rollback_register "删除程序目录"          "rm -rf /usr/local/mysql"
    rollback_register "删除数据目录"          "rm -rf /data/mysql"
    rollback_register "删除日志目录"          "rm -rf /var/log/mysql"
    rollback_register "删除配置文件"          "rm -f /etc/my.cnf"
    rollback_register "删除 socket/pid"      "rm -f /tmp/mysql.sock /var/run/mysqld/mysqld.pid"
    rollback_register "清理 PATH 配置"        "sed -i '/\/usr\/local\/mysql\/bin/d' /etc/profile"

    trap 'install_error "MySQL 安装过程中发生错误"; trap - ERR RETURN' ERR

    warn "MySQL 官方包较大（600MB~800MB），请耐心等待..."

    if [ -f "$MYSQL_TMP/$MYSQL_PKG" ]; then
        info "检测到已有安装包，跳过下载"
    else
        ask_download_source "MySQL $MYSQL_VER" "$MYSQL_URL" "$MYSQL_TMP/$MYSQL_PKG"
    fi

    # ── libncurses.so.5 软链接修复函数（内部使用）──────────────────
    # MySQL 二进制包（5.7 / 8.0 客户端工具）都链接了 libncurses.so.5
    # 新版系统只有 .so.6，需要建兼容软链接
    _fix_ncurses_symlink() {
        local lib_dirs=("/lib64" "/lib/x86_64-linux-gnu" "/lib/aarch64-linux-gnu" "/usr/lib64" "/usr/lib")
        for dir in "${lib_dirs[@]}"; do
            # 如果 .so.5 已存在（真实文件或已有链接）则跳过
            [ -e "${dir}/libncurses.so.5" ] && continue
            # 找到 .so.6 则建软链接
            if [ -f "${dir}/libncurses.so.6" ]; then
                ln -sf "${dir}/libncurses.so.6" "${dir}/libncurses.so.5"
                info "创建软链接: ${dir}/libncurses.so.5 -> libncurses.so.6"
            fi
            # tinfo 同理（mysqladmin 等工具依赖）
            [ -e "${dir}/libtinfo.so.5" ] && continue
            if [ -f "${dir}/libtinfo.so.6" ]; then
                ln -sf "${dir}/libtinfo.so.6" "${dir}/libtinfo.so.5"
                info "创建软链接: ${dir}/libtinfo.so.5 -> libtinfo.so.6"
            fi
        done
        # 刷新动态链接库缓存
        ldconfig 2>/dev/null || true
    }

    # ── 系统依赖（5.7 vs 8.0 × 各系统）──────────────────────────
    pkg_update
    if [[ "$MYSQL_MAJOR" == "5.7" ]]; then
        # 5.7 二进制包编译时链接的是 libncurses.so.5
        # 新版系统（Ubuntu 20+、CentOS Stream 9/10）只有 .so.6
        # 处理方式：优先安装兼容包，失败则建软链接
        case $PKG_MGR in
            apt)
                pkg_install libaio1 libnuma1 perl
                if apt-get install -y libncurses5 2>/dev/null; then
                    info "libncurses5 安装成功"
                else
                    warn "libncurses5 不可用（Ubuntu 22+），安装 libncurses6 并建软链接..."
                    pkg_install libncurses6
                    _fix_ncurses_symlink
                fi
                ;;
            yum)
                enable_epel_centos7
                pkg_install libaio numactl-libs perl ncurses-libs
                # CentOS 7 自带 so.5，调用一次确保链接完整
                _fix_ncurses_symlink
                ;;
            dnf)
                enable_crb
                pkg_install libaio numactl-libs perl
                # CentOS Stream 9/10：ncurses-compat-libs 专门提供 so.5 兼容层
                if dnf install -y ncurses-compat-libs 2>/dev/null; then
                    info "ncurses-compat-libs 安装成功（提供 so.5 兼容）"
                else
                    warn "ncurses-compat-libs 不可用，尝试建软链接..."
                    pkg_install ncurses-libs
                    _fix_ncurses_symlink
                fi
                ;;
        esac
    else
        # 8.0 额外需要 openssl；CentOS Stream 10 还需要 libtirpc
        # 8.0 的 mysql / mysqladmin 客户端工具同样依赖 libncurses.so.5
        case $PKG_MGR in
            apt)
                pkg_install libaio1 libnuma1 perl libssl-dev
                apt-get install -y libncurses5 2>/dev/null || _fix_ncurses_symlink
                ;;
            yum)
                enable_epel_centos7
                pkg_install libaio numactl-libs perl openssl ncurses-libs
                _fix_ncurses_symlink
                ;;
            dnf)
                enable_crb
                pkg_install libaio numactl-libs perl openssl libtirpc
                dnf install -y ncurses-compat-libs 2>/dev/null || _fix_ncurses_symlink
                ;;
        esac
    fi

    # ── 创建用户 ──
    if ! id mysql &>/dev/null; then
        useradd -r -s /sbin/nologin -M mysql
        info "创建 mysql 系统用户"
    fi

    # ── 解压 ──
    info "解压 MySQL..."
    mkdir -p "$MYSQL_INSTALL_DIR"
    local EXTRACTED_DIR
    if [[ "$MYSQL_PKG" == *.tar.xz ]]; then
        EXTRACTED_DIR=$(tar -tJf "$MYSQL_TMP/$MYSQL_PKG" 2>/dev/null | head -1 | cut -d/ -f1)             || { install_error "读取压缩包失败，文件可能损坏"; return 1; }
        tar -Jxf "$MYSQL_TMP/$MYSQL_PKG" -C /usr/local/             || { install_error "解压失败"; return 1; }
    else
        EXTRACTED_DIR=$(tar -tzf "$MYSQL_TMP/$MYSQL_PKG" 2>/dev/null | head -1 | cut -d/ -f1)             || { install_error "读取压缩包失败，文件可能损坏"; return 1; }
        tar -zxf "$MYSQL_TMP/$MYSQL_PKG" -C /usr/local/             || { install_error "解压失败"; return 1; }
    fi

    if [ -d "/usr/local/$EXTRACTED_DIR" ] && [ "$EXTRACTED_DIR" != "mysql" ]; then
        rm -rf "$MYSQL_INSTALL_DIR"
        mv "/usr/local/$EXTRACTED_DIR" "$MYSQL_INSTALL_DIR"
    fi

    # 目录先创建，权限在初始化前统一设置（见下方初始化前权限块）
    mkdir -p "$MYSQL_DATA_DIR" "$MYSQL_LOG_DIR" /var/run/mysqld

    # ── my.cnf（5.7 vs 8.0 参数差异）─────────────────────────────
    if [[ "$MYSQL_MAJOR" == "5.7" ]]; then
        cat > /etc/my.cnf <<EOF
[mysqld]
basedir=$MYSQL_INSTALL_DIR
datadir=$MYSQL_DATA_DIR
socket=/tmp/mysql.sock
pid-file=/var/run/mysqld/mysqld.pid
log-error=$MYSQL_LOG_DIR/mysql-error.log
port=3306

# 字符集
character-set-server=utf8mb4
collation-server=utf8mb4_unicode_ci

# 性能
max_connections=1000
innodb_buffer_pool_size=256M
innodb_file_per_table=ON

# 慢查询
slow_query_log=ON
slow_query_log_file=$MYSQL_LOG_DIR/mysql-slow.log
long_query_time=2

# 5.7 专有：sql_mode 含 NO_AUTO_CREATE_USER
sql_mode=STRICT_TRANS_TABLES,NO_ZERO_IN_DATE,NO_ZERO_DATE,ERROR_FOR_DIVISION_BY_ZERO,NO_AUTO_CREATE_USER,NO_ENGINE_SUBSTITUTION

[client]
socket=/tmp/mysql.sock
default-character-set=utf8mb4

[mysql]
default-character-set=utf8mb4
EOF
    else
        # 8.0：NO_AUTO_CREATE_USER 已废弃并移除；新增 binlog 参数；默认认证插件改变
        cat > /etc/my.cnf <<EOF
[mysqld]
basedir=$MYSQL_INSTALL_DIR
datadir=$MYSQL_DATA_DIR
socket=/tmp/mysql.sock
pid-file=/var/run/mysqld/mysqld.pid
log-error=$MYSQL_LOG_DIR/mysql-error.log
port=3306

# 字符集
character-set-server=utf8mb4
collation-server=utf8mb4_unicode_ci

# 性能
max_connections=1000
innodb_buffer_pool_size=256M
innodb_file_per_table=ON

# 慢查询
slow_query_log=ON
slow_query_log_file=$MYSQL_LOG_DIR/mysql-slow.log
long_query_time=2

# 8.0 专有：默认认证插件（兼容旧客户端可改为 mysql_native_password）
default_authentication_plugin=caching_sha2_password

# 8.0 专有：binlog 自动清理
binlog_expire_logs_seconds=604800
max_binlog_size=100M

# 8.0 sql_mode（已去掉废弃的 NO_AUTO_CREATE_USER）
sql_mode=STRICT_TRANS_TABLES,NO_ZERO_IN_DATE,NO_ZERO_DATE,ERROR_FOR_DIVISION_BY_ZERO,NO_ENGINE_SUBSTITUTION

[client]
socket=/tmp/mysql.sock
default-character-set=utf8mb4

[mysql]
default-character-set=utf8mb4
EOF
    fi

    # PATH
    grep -q "$MYSQL_INSTALL_DIR/bin" /etc/profile || \
        echo "export PATH=\$PATH:$MYSQL_INSTALL_DIR/bin" >> /etc/profile
    export PATH=$PATH:$MYSQL_INSTALL_DIR/bin

    # ── 初始化前：确保所有目录和文件权限正确 ──────────────────────
    # 必须在 --initialize 之前做，否则 mysqld 以 mysql 用户运行时
    # 无法写 log-error 文件，直接 Aborting
    info "设置目录权限..."

    # 1. 确保目录存在（防止前面某步因 set -e 跳过）
    mkdir -p "$MYSQL_DATA_DIR" "$MYSQL_LOG_DIR" /var/run/mysqld

    # 2. 预先创建日志文件并赋权，避免 mysqld 自己创建时因目录权限受限失败
    touch "$MYSQL_LOG_DIR/mysql-error.log"
    touch "$MYSQL_LOG_DIR/mysql-slow.log"

    # 3. 统一设置属主（递归）
    chown -R mysql:mysql "$MYSQL_DATA_DIR" "$MYSQL_LOG_DIR" /var/run/mysqld
    chown -R mysql:mysql "$MYSQL_INSTALL_DIR"

    # 4. 目录权限：mysql 用户需要 rwx
    chmod 750 "$MYSQL_DATA_DIR" "$MYSQL_LOG_DIR" /var/run/mysqld
    chmod 640 "$MYSQL_LOG_DIR/mysql-error.log" "$MYSQL_LOG_DIR/mysql-slow.log"

    # 5. 验证（调试用，正式环境可删除）
    info "权限验证："
    ls -la "$MYSQL_LOG_DIR/"
    ls -la "$(dirname $MYSQL_DATA_DIR)/" | grep "$(basename $MYSQL_DATA_DIR)"

    # ── 初始化 ──
    info "初始化 MySQL 数据库..."
    "$MYSQL_INSTALL_DIR/bin/mysqld" \
        --initialize \
        --user=mysql \
        --basedir="$MYSQL_INSTALL_DIR" \
        --datadir="$MYSQL_DATA_DIR" \
        --log-error="$MYSQL_LOG_DIR/mysql-error.log" 2>&1 | tee -a "$MYSQL_LOG_DIR/mysql-error.log"

    # 检查初始化是否成功
    if grep -q "\[ERROR\]" "$MYSQL_LOG_DIR/mysql-error.log" 2>/dev/null; then
        install_error "MySQL 初始化失败，请查看日志: $MYSQL_LOG_DIR/mysql-error.log"
        return 1
    fi

    local TMP_PASS
    TMP_PASS=$(grep 'temporary password' "$MYSQL_LOG_DIR/mysql-error.log" 2>/dev/null \
               | awk '{print $NF}' | tail -1 || echo "")

    # ── systemd 服务（关键区别：5.7 vs 8.0 守护进程方式）──────────
    #
    #  MySQL 5.7：支持 --daemonize，mysqld 自身 fork 到后台
    #             → systemd Type=forking
    #
    #  MySQL 8.0：--daemonize 已弃用，推荐前台运行由 systemd 管理
    #             → systemd Type=simple，无需 --daemonize 参数
    #
    if [[ "$MYSQL_MAJOR" == "5.7" ]]; then
        cat > /etc/systemd/system/mysqld.service <<EOF
[Unit]
Description=MySQL Server $MYSQL_VER
After=network.target

[Service]
User=mysql
Group=mysql
# 5.7：mysqld 自身 fork 后台，Type=forking 与 --daemonize 匹配
Type=forking
PIDFile=/var/run/mysqld/mysqld.pid
ExecStartPre=/bin/mkdir -p /var/run/mysqld
ExecStartPre=/bin/chown mysql:mysql /var/run/mysqld
ExecStart=$MYSQL_INSTALL_DIR/bin/mysqld \\
    --daemonize \\
    --pid-file=/var/run/mysqld/mysqld.pid
ExecStop=$MYSQL_INSTALL_DIR/bin/mysqladmin \\
    -S /tmp/mysql.sock -u root shutdown
Restart=on-failure
RestartSec=5
LimitNOFILE=65535

[Install]
WantedBy=multi-user.target
EOF
    else
        # 8.0：前台运行，systemd 全权管理进程
        cat > /etc/systemd/system/mysqld.service <<EOF
[Unit]
Description=MySQL Server $MYSQL_VER
After=network.target

[Service]
User=mysql
Group=mysql
# 8.0：不使用 --daemonize（已废弃），前台运行由 systemd 托管
Type=simple
ExecStartPre=/bin/mkdir -p /var/run/mysqld
ExecStartPre=/bin/chown mysql:mysql /var/run/mysqld
ExecStart=$MYSQL_INSTALL_DIR/bin/mysqld
ExecStop=$MYSQL_INSTALL_DIR/bin/mysqladmin \\
    -S /tmp/mysql.sock -u root shutdown
Restart=on-failure
RestartSec=5
LimitNOFILE=65535
# 8.0 首次启动较慢，延长超时
TimeoutStartSec=120

[Install]
WantedBy=multi-user.target
EOF
    fi

    systemctl daemon-reload
    systemctl enable mysqld
    systemctl start mysqld

    # ── 等待 socket 就绪（最多 60 秒）────────────────────────────
    # mysqld 启动到 socket 可用有几秒延迟，直接执行 mysqladmin 会报
    # "Can't connect ... through socket (111)"，必须轮询等待
    info "等待 MySQL socket 就绪..."
    local _waited=0
    while [ $_waited -lt 60 ]; do
        if [ -S /tmp/mysql.sock ]; then
            success "MySQL socket 已就绪（等待 ${_waited}s）"
            break
        fi
        sleep 2
        _waited=$((_waited + 2))
    done
    if [ ! -S /tmp/mysql.sock ]; then
        warn "MySQL socket 60s 内未就绪，请手动检查："
        warn "  journalctl -u mysqld -n 50"
        warn "  cat $MYSQL_LOG_DIR/mysql-error.log"
    fi

    rm -rf "$MYSQL_TMP"
    trap - ERR
    rollback_clear
    success "MySQL $MYSQL_VER 安装完成！"
    echo -e "  安装路径: ${YELLOW}$MYSQL_INSTALL_DIR${NC}"
    echo -e "  数据目录: ${YELLOW}$MYSQL_DATA_DIR${NC}"
    echo -e "  配置文件: ${YELLOW}/etc/my.cnf${NC}"

    if [ -n "$TMP_PASS" ]; then
        echo -e "  初始密码: ${RED}$TMP_PASS${NC}"
        echo ""
        echo -e "  ${YELLOW}▶ 请尽快登录并修改密码:${NC}"
        echo -e "    mysql -uroot -p'${TMP_PASS}' -S /tmp/mysql.sock"
        echo -e "    ALTER USER 'root'@'localhost' IDENTIFIED BY 'YourNewPassword!';"
        if [[ "$MYSQL_MAJOR" != "5.7" ]]; then
            echo ""
            echo -e "  ${YELLOW}▶ 若旧客户端报认证错误（caching_sha2_password）:${NC}"
            echo -e "    ALTER USER 'root'@'localhost' IDENTIFIED WITH mysql_native_password BY 'YourNewPassword!';"
        fi
    fi
}

# ============================================================
#         ██╗ █████╗ ██╗   ██╗ █████╗
#        ██╔╝██╔══██╗██║   ██║██╔══██╗
#       ██╔╝ ███████║██║   ██║███████║
#      ██╔╝  ██╔══██║╚██╗ ██╔╝██╔══██║
#     ██╔╝   ██║  ██║ ╚████╔╝ ██║  ██║
# ============================================================
install_java() {
    echo ""
    echo -e "${BLUE}==============================${NC}"
    echo -e "${BLUE}  安装 Java（压缩包方式）${NC}"
    echo -e "${BLUE}==============================${NC}"

    echo "请选择 Java 版本:"
    echo "  1) OpenJDK 21 LTS (推荐)"
    echo "  2) OpenJDK 17 LTS"
    echo "  3) OpenJDK 11 LTS"
    echo "  4) OpenJDK 8"
    echo "  5) Oracle JDK（需手动下载）"
    echo "  6) 自定义版本"
    read -rp "请输入选项 [1-6]: " java_choice

    local ARCH; ARCH=$(uname -m)
    local JDK_ARCH="x64"
    [ "$ARCH" = "aarch64" ] && JDK_ARCH="aarch64"

    local JAVA_INSTALL_BASE="/usr/local/java"
    mkdir -p "$JAVA_INSTALL_BASE"
    local TMP_DIR="/tmp/java_install"
    mkdir -p "$TMP_DIR"
    local JDK_URL JDK_PKG JAVA_VER JAVA_FULL

    case $java_choice in
        1)
            JAVA_VER="21"; JAVA_FULL="21.0.2"
            JDK_PKG="openjdk-${JAVA_FULL}_linux-${JDK_ARCH}_bin.tar.gz"
            JDK_URL="https://download.java.net/java/GA/jdk${JAVA_VER}/${JAVA_FULL}/jdk-${JAVA_FULL}_linux-${JDK_ARCH}_bin.tar.gz"
            ;;
        2)
            JAVA_VER="17"; JAVA_FULL="17.0.10"
            JDK_PKG="OpenJDK17U-jdk_${JDK_ARCH}_linux_hotspot_${JAVA_FULL}_7.tar.gz"
            JDK_URL="https://github.com/adoptium/temurin17-binaries/releases/download/jdk-${JAVA_FULL}%2B7/${JDK_PKG}"
            ;;
        3)
            JAVA_VER="11"; JAVA_FULL="11.0.22"
            JDK_PKG="OpenJDK11U-jdk_${JDK_ARCH}_linux_hotspot_${JAVA_FULL}_7.tar.gz"
            JDK_URL="https://github.com/adoptium/temurin11-binaries/releases/download/jdk-${JAVA_FULL}%2B7/${JDK_PKG}"
            ;;
        4)
            JAVA_VER="8"; JAVA_FULL="8u402"
            JDK_PKG="OpenJDK8U-jdk_${JDK_ARCH}_linux_hotspot_${JAVA_FULL}b06.tar.gz"
            JDK_URL="https://github.com/adoptium/temurin8-binaries/releases/download/jdk${JAVA_FULL}-b06/${JDK_PKG}"
            ;;
        5)
            JAVA_VER="custom"; JDK_URL=""
            warn "Oracle JDK 请先到 https://www.oracle.com/java/technologies/downloads/ 下载"
            read -rp "请输入压缩包完整路径: " manual_pkg
            [ -f "$manual_pkg" ] || error "文件不存在: $manual_pkg"
            JDK_PKG=$(basename "$manual_pkg")
            cp "$manual_pkg" "$TMP_DIR/$JDK_PKG"
            ;;
        6)
            read -rp "请输入主版本号 (如 21): " JAVA_VER
            read -rp "请输入完整版本号 (如 21.0.2): " JAVA_FULL
            JDK_PKG="openjdk-${JAVA_FULL}_linux-${JDK_ARCH}_bin.tar.gz"
            JDK_URL="https://download.java.net/java/GA/jdk${JAVA_VER}/${JAVA_FULL}/jdk-${JAVA_FULL}_linux-${JDK_ARCH}_bin.tar.gz"
            ;;
        *)
            JAVA_VER="17"; JAVA_FULL="17.0.10"
            JDK_PKG="OpenJDK17U-jdk_${JDK_ARCH}_linux_hotspot_${JAVA_FULL}_7.tar.gz"
            JDK_URL="https://github.com/adoptium/temurin17-binaries/releases/download/jdk-${JAVA_FULL}%2B7/${JDK_PKG}"
            ;;
    esac

    info "将安装 Java $JAVA_VER"

    # ── 回滚：清理安装产物 ──
    rollback_clear
    rollback_register "删除 JDK 目录"         "rm -rf /usr/local/java/jdk*"
    rollback_register "删除环境变量文件"        "rm -f /etc/profile.d/java.sh"
    rollback_register "清理 alternatives(java)" "update-alternatives --remove-all java 2>/dev/null || true"
    rollback_register "清理 alternatives(javac)" "update-alternatives --remove-all javac 2>/dev/null || true"

    trap 'install_error "Java 安装过程中发生错误"; trap - ERR RETURN' ERR

    if [ -n "$JDK_URL" ] && [ ! -f "$TMP_DIR/$JDK_PKG" ]; then
        ask_download_source "Java $JAVA_VER" "$JDK_URL" "$TMP_DIR/$JDK_PKG"
    elif [ -f "$TMP_DIR/$JDK_PKG" ]; then
        info "检测到已有安装包，跳过下载"
    fi

    info "解压 JDK..."
    tar -xzf "$TMP_DIR/$JDK_PKG" -C "$JAVA_INSTALL_BASE/" 2>/dev/null || \
    tar -xJf "$TMP_DIR/$JDK_PKG" -C "$JAVA_INSTALL_BASE/" 2>/dev/null || \
    { install_error "解压失败，请检查压缩包完整性"; return 1; }

    local JDK_DIR
    JDK_DIR=$(ls -d "${JAVA_INSTALL_BASE}"/jdk* 2>/dev/null | sort -V | tail -1)
    [ -d "$JDK_DIR" ] || error "未找到 JDK 目录"

    local JAVA_HOME="$JDK_DIR"
    cat > /etc/profile.d/java.sh <<EOF
export JAVA_HOME=$JAVA_HOME
export JRE_HOME=\$JAVA_HOME
export CLASSPATH=.:\$JAVA_HOME/lib
export PATH=\$PATH:\$JAVA_HOME/bin
EOF
    chmod +x /etc/profile.d/java.sh
    # shellcheck source=/dev/null
    source /etc/profile.d/java.sh

    if command -v update-alternatives &>/dev/null; then
        update-alternatives --install /usr/bin/java  java  "$JAVA_HOME/bin/java"  100
        update-alternatives --install /usr/bin/javac javac "$JAVA_HOME/bin/javac" 100
        update-alternatives --set java  "$JAVA_HOME/bin/java"
        update-alternatives --set javac "$JAVA_HOME/bin/javac"
    fi

    rm -rf "$TMP_DIR"
    trap - ERR
    rollback_clear
    success "Java $JAVA_VER 安装完成！"
    echo -e "  JAVA_HOME: ${YELLOW}$JAVA_HOME${NC}"
    echo -e "  环境变量:  ${YELLOW}/etc/profile.d/java.sh${NC}"
    echo -e "  ${YELLOW}执行 'source /etc/profile.d/java.sh' 或重新登录后生效${NC}"
    "$JAVA_HOME/bin/java" -version
}

# ============================================================
#   ███╗   ██╗ ██████╗ ██╗███╗   ██╗██╗  ██╗
#   ████╗  ██║██╔════╝ ██║████╗  ██║╚██╗██╔╝
#   ██╔██╗ ██║██║  ███╗██║██╔██╗ ██║ ╚███╔╝
#   ██║╚██╗██║██║   ██║██║██║╚██╗██║ ██╔██╗
#   ██║ ╚████║╚██████╔╝██║██║ ╚████║██╔╝ ██╗
# ============================================================
install_nginx() {
    echo ""
    echo -e "${BLUE}==============================${NC}"
    echo -e "${BLUE}  安装 Nginx${NC}"
    echo -e "${BLUE}==============================${NC}"

    echo "请选择安装方式:"
    echo "  1) 包管理器安装（快速）"
    echo "  2) 源码编译安装（可指定精确版本）"
    read -rp "请输入选项 [1-2]: " nginx_install_type

    if [ "$nginx_install_type" = "2" ]; then
        # ══════════════════════════════════════════
        # 源码编译安装
        # ══════════════════════════════════════════
        echo ""
        echo "请选择 Nginx 版本:"
        echo "  1) Nginx 1.26.1 (最新稳定版)"
        echo "  2) Nginx 1.24.0"
        echo "  3) Nginx 1.22.1"
        echo "  4) Nginx 1.20.2"
        echo "  5) 自定义版本"
        read -rp "请输入选项 [1-5]: " nginx_ver_choice

        local NGINX_VER
        case $nginx_ver_choice in
            1) NGINX_VER="1.26.1" ;;
            2) NGINX_VER="1.24.0" ;;
            3) NGINX_VER="1.22.1" ;;
            4) NGINX_VER="1.20.2" ;;
            5) read -rp "请输入 Nginx 版本号 (如 1.24.0): " NGINX_VER ;;
            *) NGINX_VER="1.26.1" ;;
        esac

        info "将编译安装 Nginx $NGINX_VER"

        # ── 回滚：清理编译安装产物 ──
        rollback_clear
        rollback_register "停止 Nginx 服务"      "systemctl stop nginx 2>/dev/null || true"
        rollback_register "禁用 Nginx 服务"      "systemctl disable nginx 2>/dev/null || true"
        rollback_register "删除 systemd 服务"    "rm -f /etc/systemd/system/nginx.service; systemctl daemon-reload"
        rollback_register "删除程序目录"          "rm -rf /usr/local/nginx"
        rollback_register "删除 nginx 二进制"    "rm -f /usr/sbin/nginx"
        rollback_register "删除配置目录"          "rm -rf /etc/nginx"
        rollback_register "删除日志目录"          "rm -rf /var/log/nginx"

        trap 'install_error "Nginx 安装过程中发生错误"; trap - ERR RETURN' ERR

        info "安装编译依赖（当前系统: $OS $OS_VER）..."

        # ── 编译依赖：按系统+版本精确安装 ────────────────────────
        case $OS in

            ubuntu|debian)
                # Ubuntu 16~24 包名统一，全部可用
                pkg_update
                pkg_install \
                    gcc make wget \
                    libpcre3 libpcre3-dev \
                    zlib1g zlib1g-dev \
                    libssl-dev \
                    libxml2 libxml2-dev \
                    libxslt1-dev \
                    libgd-dev \
                    libgeoip-dev \
                    libperl-dev
                ;;

            centos)
                case $OS_MAJOR in
                    7)
                        # CentOS 7：yum + EPEL
                        # GeoIP、gd 在 EPEL 仓库，需先启用
                        enable_epel_centos7
                        yum install -y \
                            gcc gcc-c++ make wget \
                            pcre pcre-devel \
                            zlib zlib-devel \
                            openssl openssl-devel \
                            libxml2 libxml2-devel \
                            libxslt libxslt-devel \
                            gd gd-devel \
                            GeoIP GeoIP-devel \
                            perl perl-devel \
                            perl-ExtUtils-Embed
                        ;;

                    8|9)
                        # CentOS Stream 8/9：dnf + CRB
                        # GeoIP-devel 已从官方仓库移除，改用 maxminddb
                        enable_crb
                        dnf install -y \
                            gcc gcc-c++ make wget \
                            pcre pcre-devel \
                            zlib zlib-devel \
                            openssl openssl-devel \
                            libxml2 libxml2-devel \
                            libxslt libxslt-devel \
                            gd gd-devel \
                            perl perl-devel \
                            perl-ExtUtils-Embed
                        # 可选：MaxMind GeoIP2（替代旧 GeoIP）
                        dnf install -y libmaxminddb libmaxminddb-devel 2>/dev/null || \
                            warn "libmaxminddb 不可用，GeoIP 模块将跳过"
                        ;;

                    10|*)
                        # CentOS Stream 10：dnf + CRB
                        # pcre 已升级为 pcre2；GeoIP 同样用 maxminddb
                        enable_crb
                        dnf install -y \
                            gcc gcc-c++ make wget \
                            pcre2 pcre2-devel \
                            zlib zlib-devel \
                            openssl openssl-devel \
                            libxml2 libxml2-devel \
                            libxslt libxslt-devel \
                            gd gd-devel \
                            perl perl-devel \
                            perl-ExtUtils-Embed
                        dnf install -y libmaxminddb libmaxminddb-devel 2>/dev/null || \
                            warn "libmaxminddb 不可用，GeoIP 模块将跳过"
                        ;;
                esac
                ;;
        esac

        # ── 下载 & 编译 ──────────────────────────────────────────
        local TMP_DIR="/tmp/nginx_install"
        mkdir -p "$TMP_DIR"
        local NGINX_TAR="nginx-${NGINX_VER}.tar.gz"
        local NGINX_DEFAULT_URL="http://nginx.org/download/${NGINX_TAR}"

        ask_download_source "Nginx $NGINX_VER" "$NGINX_DEFAULT_URL" "$TMP_DIR/$NGINX_TAR"

        info "开始编译 Nginx $NGINX_VER ..."
        cd "$TMP_DIR"
        tar xzf "$NGINX_TAR" || { install_error "解压失败"; return 1; }
        cd "nginx-${NGINX_VER}"

        # 动态决定是否启用 GeoIP 模块
        local GEOIP_OPT=""
        if [ -f /usr/include/GeoIP.h ]; then
            GEOIP_OPT="--with-http_geoip_module"
            info "检测到 GeoIP，启用 --with-http_geoip_module"
        else
            warn "未检测到 GeoIP 头文件，跳过 --with-http_geoip_module"
        fi

        ./configure \
            --prefix=/usr/local/nginx \
            --sbin-path=/usr/sbin/nginx \
            --conf-path=/etc/nginx/nginx.conf \
            --error-log-path=/var/log/nginx/error.log \
            --http-log-path=/var/log/nginx/access.log \
            --pid-path=/var/run/nginx.pid \
            --with-http_ssl_module \
            --with-http_v2_module \
            --with-http_gzip_static_module \
            --with-http_stub_status_module \
            --with-http_realip_module \
            --with-http_sub_module \
            --with-http_xslt_module \
            --with-http_image_filter_module \
            --with-stream \
            --with-stream_ssl_module \
            --with-pcre \
            --with-threads \
            $GEOIP_OPT

        make -j"$(nproc)"
        make install

        mkdir -p /etc/nginx/conf.d /var/log/nginx
        cd / && rm -rf "$TMP_DIR"
        trap - ERR
        rollback_clear

    else
        # ══════════════════════════════════════════
        # 包管理器安装
        # ══════════════════════════════════════════
        echo ""
        echo "请选择 Nginx 版本来源:"
        echo "  1) 系统默认仓库"
        echo "  2) Nginx 官方仓库（最新稳定版）"
        read -rp "请输入选项 [1-2]: " nginx_repo_choice

        if [ "$nginx_repo_choice" = "2" ]; then
            info "配置 Nginx 官方仓库（$OS $OS_MAJOR）..."
            case $OS in
                ubuntu|debian)
                    pkg_install gnupg2 curl lsb-release
                    curl -fsSL https://nginx.org/keys/nginx_signing.key \
                        | gpg --dearmor -o /etc/apt/trusted.gpg.d/nginx.gpg
                    echo "deb https://nginx.org/packages/ubuntu $(lsb_release -cs) nginx" \
                        > /etc/apt/sources.list.d/nginx.list
                    pkg_update
                    ;;

                centos)
                    # nginx.org 的 baseurl 按系统版本区分
                    local NGINX_REPO_BASE
                    case $OS_MAJOR in
                        7)  NGINX_REPO_BASE="centos/7" ;;
                        8)  NGINX_REPO_BASE="centos/8" ;;
                        # CentOS Stream 9/10 复用 rhel/9 仓库（nginx 官方提供）
                        9|10|*) NGINX_REPO_BASE="rhel/9" ;;
                    esac
                    cat > /etc/yum.repos.d/nginx.repo <<EOF
[nginx-stable]
name=nginx stable repo
baseurl=http://nginx.org/packages/${NGINX_REPO_BASE}/\$basearch/
gpgcheck=1
enabled=1
gpgkey=https://nginx.org/keys/nginx_signing.key
EOF
                    ;;
            esac
        fi

        pkg_update
        pkg_install nginx
        local NGINX_VER
        NGINX_VER=$(nginx -v 2>&1 | grep -oP '\d+\.\d+\.\d+' || echo "unknown")
    fi

    # ── systemd 服务（编译安装时注册，包管理器安装一般自带）──
    if ! systemctl list-unit-files 2>/dev/null | grep -q '^nginx.service'; then
        cat > /etc/systemd/system/nginx.service <<'EOF'
[Unit]
Description=Nginx HTTP Server
After=network.target

[Service]
Type=forking
PIDFile=/var/run/nginx.pid
ExecStartPre=/usr/sbin/nginx -t -q
ExecStart=/usr/sbin/nginx
ExecReload=/bin/kill -s HUP $MAINPID
ExecStop=/bin/kill -s QUIT $MAINPID
PrivateTmp=true
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
    fi

    systemctl daemon-reload
    systemctl enable nginx
    systemctl start nginx

    success "Nginx 安装完成！"
    echo -e "  配置文件: ${YELLOW}/etc/nginx/nginx.conf${NC}"
    echo -e "  日志目录: ${YELLOW}/var/log/nginx/${NC}"
    nginx -v 2>&1
}

# ============================================================
#  卸载函数
# ============================================================

# ── 通用确认提示 ──────────────────────────────────────────────
confirm_uninstall() {
    local name="$1"
    echo ""
    echo -e "${RED}!!!  警告：即将卸载 $name，此操作不可逆  !!!${NC}"
    read -rp "请输入 yes 确认卸载: " _confirm
    [[ "$_confirm" == "yes" ]] || { warn "已取消卸载"; return 1; }
    return 0
}

# ────────────────────────────────────────────────────────────
# 卸载 Redis
# ────────────────────────────────────────────────────────────
uninstall_redis() {
    echo ""
    echo -e "${BLUE}==============================${NC}"
    echo -e "${BLUE}  卸载 Redis${NC}"
    echo -e "${BLUE}==============================${NC}"

    confirm_uninstall "Redis" || return

    # 询问是否保留数据
    read -rp "是否保留 Redis 数据和配置文件? [y/N]: " keep_data

    # 停止并禁用服务
    if systemctl is-active redis &>/dev/null; then
        info "停止 Redis 服务..."
        systemctl stop redis
    fi
    if systemctl is-enabled redis &>/dev/null 2>&1; then
        systemctl disable redis
    fi

    # 删除 systemd 服务文件
    rm -f /etc/systemd/system/redis.service
    systemctl daemon-reload
    systemctl reset-failed 2>/dev/null || true

    # 删除程序文件
    if [ -d /usr/local/redis ]; then
        info "删除程序目录 /usr/local/redis ..."
        rm -rf /usr/local/redis
    fi

    # 删除数据和配置（按用户选择）
    if [[ "$keep_data" =~ ^[Yy]$ ]]; then
        warn "已保留配置: /etc/redis/  数据: /var/lib/redis/  日志: /var/log/redis/"
    else
        info "删除配置、数据、日志..."
        rm -rf /etc/redis /var/lib/redis /var/log/redis
    fi

    # 清理 PATH
    sed -i '/\/usr\/local\/redis\/bin/d' /etc/profile

    success "Redis 卸载完成！"
}

# ────────────────────────────────────────────────────────────
# 卸载 MySQL
# ────────────────────────────────────────────────────────────
uninstall_mysql() {
    echo ""
    echo -e "${BLUE}==============================${NC}"
    echo -e "${BLUE}  卸载 MySQL${NC}"
    echo -e "${BLUE}==============================${NC}"

    confirm_uninstall "MySQL" || return

    read -rp "是否保留 MySQL 数据和配置文件? [y/N]: " keep_data

    # 停止并禁用服务
    if systemctl is-active mysqld &>/dev/null; then
        info "停止 MySQL 服务..."
        # 先尝试正常关闭
        /usr/local/mysql/bin/mysqladmin -S /tmp/mysql.sock -u root shutdown 2>/dev/null || \
            systemctl stop mysqld 2>/dev/null || true
    fi
    if systemctl is-enabled mysqld &>/dev/null 2>&1; then
        systemctl disable mysqld
    fi

    # 删除 systemd 服务文件
    rm -f /etc/systemd/system/mysqld.service
    systemctl daemon-reload
    systemctl reset-failed 2>/dev/null || true

    # 删除程序文件
    if [ -d /usr/local/mysql ]; then
        info "删除程序目录 /usr/local/mysql ..."
        rm -rf /usr/local/mysql
    fi

    # 删除 socket / pid
    rm -f /tmp/mysql.sock /var/run/mysqld/mysqld.pid

    # 删除数据和配置（按用户选择）
    if [[ "$keep_data" =~ ^[Yy]$ ]]; then
        warn "已保留配置: /etc/my.cnf  数据: /data/mysql/  日志: /var/log/mysql/"
    else
        info "删除配置、数据、日志..."
        rm -rf /data/mysql /var/log/mysql
        rm -f  /etc/my.cnf
    fi

    # 删除 mysql 系统用户
    read -rp "是否删除 mysql 系统用户? [y/N]: " del_user
    if [[ "$del_user" =~ ^[Yy]$ ]]; then
        userdel mysql 2>/dev/null && info "已删除 mysql 用户" || true
    fi

    # 清理 PATH
    sed -i '/\/usr\/local\/mysql\/bin/d' /etc/profile

    success "MySQL 卸载完成！"
}

# ────────────────────────────────────────────────────────────
# 卸载 Java
# ────────────────────────────────────────────────────────────
uninstall_java() {
    echo ""
    echo -e "${BLUE}==============================${NC}"
    echo -e "${BLUE}  卸载 Java${NC}"
    echo -e "${BLUE}==============================${NC}"

    # 列出已安装的 JDK 目录
    local jdk_dirs=()
    while IFS= read -r d; do
        jdk_dirs+=("$d")
    done < <(ls -d /usr/local/java/jdk* 2>/dev/null | sort -V)

    if [ ${#jdk_dirs[@]} -eq 0 ]; then
        warn "未检测到通过本脚本安装的 JDK（路径: /usr/local/java/jdk*）"
        return
    fi

    echo "检测到以下已安装的 JDK:"
    local i=1
    for d in "${jdk_dirs[@]}"; do
        echo "  $i) $d"
        ((i++))
    done
    echo "  a) 全部卸载"

    read -rp "请输入要卸载的编号（或 a）: " jdk_choice

    local targets=()
    if [[ "$jdk_choice" == "a" ]]; then
        targets=("${jdk_dirs[@]}")
    elif [[ "$jdk_choice" =~ ^[0-9]+$ ]] && [ "$jdk_choice" -ge 1 ] && [ "$jdk_choice" -le ${#jdk_dirs[@]} ]; then
        targets=("${jdk_dirs[$((jdk_choice-1))]}")
    else
        warn "无效选项，取消卸载"; return
    fi

    confirm_uninstall "Java (${targets[*]})" || return

    for jdk_dir in "${targets[@]}"; do
        info "删除 $jdk_dir ..."
        rm -rf "$jdk_dir"

        # 清理 alternatives
        if command -v update-alternatives &>/dev/null; then
            update-alternatives --remove java  "$jdk_dir/bin/java"  2>/dev/null || true
            update-alternatives --remove javac "$jdk_dir/bin/javac" 2>/dev/null || true
        fi
    done

    # 如果 /usr/local/java 已空则删除目录
    if [ -d /usr/local/java ] && [ -z "$(ls -A /usr/local/java 2>/dev/null)" ]; then
        rmdir /usr/local/java
    fi

    # 删除环境变量文件
    read -rp "是否删除环境变量文件 /etc/profile.d/java.sh? [y/N]: " del_env
    if [[ "$del_env" =~ ^[Yy]$ ]]; then
        rm -f /etc/profile.d/java.sh
        info "已删除 /etc/profile.d/java.sh，重新登录后生效"
    fi

    success "Java 卸载完成！"
}

# ────────────────────────────────────────────────────────────
# 卸载 Nginx
# ────────────────────────────────────────────────────────────
uninstall_nginx() {
    echo ""
    echo -e "${BLUE}==============================${NC}"
    echo -e "${BLUE}  卸载 Nginx${NC}"
    echo -e "${BLUE}==============================${NC}"

    confirm_uninstall "Nginx" || return

    read -rp "是否保留 Nginx 配置和日志文件? [y/N]: " keep_data

    # 停止并禁用服务
    if systemctl is-active nginx &>/dev/null; then
        info "停止 Nginx 服务..."
        systemctl stop nginx
    fi
    if systemctl is-enabled nginx &>/dev/null 2>&1; then
        systemctl disable nginx
    fi

    # 判断是编译安装还是包管理器安装
    local nginx_bin
    nginx_bin=$(command -v nginx 2>/dev/null || echo "")

    if [ -d /usr/local/nginx ] || [ -f /usr/sbin/nginx ]; then
        # 编译安装的卸载
        info "检测到编译安装，删除程序文件..."
        rm -rf /usr/local/nginx
        rm -f  /usr/sbin/nginx
        rm -f  /etc/systemd/system/nginx.service
        systemctl daemon-reload
        systemctl reset-failed 2>/dev/null || true
    else
        # 包管理器安装的卸载
        info "检测到包管理器安装，使用包管理器卸载..."
        case $PKG_MGR in
            apt)
                apt-get remove -y nginx nginx-common nginx-full nginx-core 2>/dev/null || true
                apt-get autoremove -y 2>/dev/null || true
                rm -f /etc/apt/sources.list.d/nginx.list
                rm -f /etc/apt/trusted.gpg.d/nginx.gpg
                ;;
            yum)
                yum remove -y nginx 2>/dev/null || true
                rm -f /etc/yum.repos.d/nginx.repo
                ;;
            dnf)
                dnf remove -y nginx 2>/dev/null || true
                rm -f /etc/yum.repos.d/nginx.repo
                ;;
        esac
    fi

    # 删除配置和日志（按用户选择）
    if [[ "$keep_data" =~ ^[Yy]$ ]]; then
        warn "已保留配置: /etc/nginx/  日志: /var/log/nginx/"
    else
        info "删除配置、日志..."
        rm -rf /etc/nginx /var/log/nginx
    fi

    # 清理 pid 文件
    rm -f /var/run/nginx.pid

    success "Nginx 卸载完成！"
}

# ============================================================
#  卸载子菜单
# ============================================================
show_uninstall_menu() {
    clear
    echo -e "${RED}"
    echo "╔══════════════════════════════════════════╗"
    echo "║           卸载菜单                       ║"
    echo "╠══════════════════════════════════════════╣"
    echo "║  1) 卸载 Redis                           ║"
    echo "║  2) 卸载 MySQL                           ║"
    echo "║  3) 卸载 Java                            ║"
    echo "║  4) 卸载 Nginx                           ║"
    echo "║  5) 全部卸载                             ║"
    echo "║  0) 返回主菜单                           ║"
    echo "╚══════════════════════════════════════════╝"
    echo -e "${NC}"
    read -rp "请输入选项 [0-5]: " unsub_choice

    case $unsub_choice in
        1) uninstall_redis  ;;
        2) uninstall_mysql  ;;
        3) uninstall_java   ;;
        4) uninstall_nginx  ;;
        5)
            uninstall_redis
            uninstall_mysql
            uninstall_java
            uninstall_nginx
            ;;
        0) return ;;   # 返回主菜单，由外层 while 判断
        *) warn "无效选项" ; return ;;
    esac

    echo ""
    read -rp "按 Enter 继续..."
}

# ============================================================
#  主菜单
# ============================================================
show_menu() {
    clear
    echo -e "${CYAN}"
    echo "╔══════════════════════════════════════════╗"
    echo "║       一键安装脚本 v2.0                  ║"
    echo "║  Redis / MySQL / Java / Nginx            ║"
    echo "╠══════════════════════════════════════════╣"
    echo "║  系统: $(printf '%-34s' "$OS $OS_VER")║"
    echo "╠══════════════════════════════════════════╣"
    echo "║  ── 安装 ─────────────────────────────  ║"
    echo "║  1) 安装 Redis                           ║"
    echo "║  2) 安装 MySQL  (压缩包)                 ║"
    echo "║  3) 安装 Java   (压缩包)                 ║"
    echo "║  4) 安装 Nginx                           ║"
    echo "║  5) 全部安装                             ║"
    echo "║  ── 卸载 ─────────────────────────────  ║"
    echo "║  6) 卸载菜单                             ║"
    echo "║  ────────────────────────────────────── ║"
    echo "║  0) 退出                                 ║"
    echo "╚══════════════════════════════════════════╝"
    echo -e "${NC}"
    read -rp "请输入选项 [0-6]: " main_choice
}

# ────────────────────────────────────────────────────────────
# 入口
# ────────────────────────────────────────────────────────────
check_root
detect_os

while true; do
    show_menu
    case $main_choice in
        1) install_redis ;;
        2) install_mysql ;;
        3) install_java  ;;
        4) install_nginx ;;
        5)
            install_redis
            install_mysql
            install_java
            install_nginx
            ;;
        6)
            # 进入卸载子菜单（循环，直到用户选 0 返回）
            while true; do
                show_uninstall_menu
                [[ "$unsub_choice" == "0" ]] && break
            done
            continue
            ;;
        0)
            info "退出安装脚本，再见！"
            exit 0
            ;;
        *)
            warn "无效选项，请重新输入"
            ;;
    esac

    echo ""
    read -rp "按 Enter 返回主菜单..."
done
