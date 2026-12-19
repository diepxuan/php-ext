#!/usr/bin/env bash
#!/bin/bash

set -e
# set -u

export DEBIAN_FRONTEND=noninteractive

# Usage:
#   error MESSAGE
error() {
    echo "::error::$*"
}

# Usage:
#   end_group
end_group() {
    echo "::endgroup::"
}

# Usage:
#   start_group GROUP_NAME
start_group() {
    echo "::group::$*"
}

env() {
    GITHUB_ENV=${GITHUB_ENV:-.env}
    param=$1
    value="${@:2}"
    grep -q "^$param=" $GITHUB_ENV &&
        sed -i "s|^$param=.*|$param=$value|" $GITHUB_ENV ||
        echo "$param=$value" >>$GITHUB_ENV
    export $param="$value"
    echo $param: $value
}
# SUDO=sudo
# command -v sudo &>/dev/null || SUDO=''
run_as_sudo() {
    _SUDO=sudo
    command -v sudo &>/dev/null || _SUDO=''
    echo "Running as sudo: $*"
    # PHẢI quote "$@". Không quote thì mỗi arg còn bị word-split: một sed
    # expression chứa dấu cách, ví dụ
    #   sed -i -e 's| buster/updates| buster/updates|g' file
    # bị tách thành nhiều arg và sed chết:
    #   sed: -e expression #5, char 2: unterminated `s' command
    # Đã gặp thật ở job archive-keyring buster, run 50275577359.
    if [[ $EUID -ne 0 ]]; then
        $_SUDO "$@"
    else
        "$@"
    fi
}
SUDO=${SUDO:-'run_as_sudo'}

start_group "Dynamically set environment variable"
# directory
env source_dir $(dirname $(realpath "$BASH_SOURCE"))
env debian_dir $(realpath $source_dir/debian)
env build_dir $(realpath $source_dir/build)
env pwd_dir $(realpath $(dirname $source_dir))
env dists_dir $(realpath $pwd_dir/dists)
env ppa_dir $(realpath $pwd_dir/ppa)

# user evironment
env email ductn@diepxuan.com
env DEBEMAIL ductn@diepxuan.com
env EMAIL ductn@diepxuan.com
env DEBFULLNAME Tran Ngoc Duc
env NAME Tran Ngoc Duc

# gpg key
env GPG_KEY_ID $GPG_KEY_ID
env GPG_KEY $GPG_KEY
env DEB_SIGN_KEYID $DEB_SIGN_KEYID

# debian
env changelog $(realpath $debian_dir/changelog)
env control $(realpath $debian_dir/control)
env controlin $(realpath $debian_dir/control.in)
env rules $(realpath $debian_dir/rules)
env timelog "$(Lang=C date -R)"

# plugin
env repository ${repository:-diepxuan/$MODULE}
env owner $(echo $repository | cut -d '/' -f1)
env project $(echo $repository | cut -d '/' -f2)
env module $(echo $project | sed 's/^php-//g')

# os evironment
[[ -f /etc/os-release ]] && . /etc/os-release
[[ -f /etc/lsb-release ]] && . /etc/lsb-release
CODENAME=${CODENAME:-$DISTRIB_CODENAME}
CODENAME=${CODENAME:-$VERSION_CODENAME}
CODENAME=${CODENAME:-$UBUNTU_CODENAME}

RELEASE=${RELEASE:-$(echo $DISTRIB_DESCRIPTION | awk '{print $2}')}
RELEASE=${RELEASE:-$(echo $VERSION | awk '{print $1}')}
RELEASE=${RELEASE:-$(echo $PRETTY_NAME | awk '{print $2}')}
RELEASE=${RELEASE:-${DISTRIB_RELEASE}}
RELEASE=${RELEASE:-${VERSION_ID}}
# RELEASE=$(echo "$RELEASE" | awk -F. '{print $1"."$2}')
RELEASE=$(echo "$RELEASE" | cut -d. -f1-2)
RELEASE=$(echo "$RELEASE" | tr '[:upper:]' '[:lower:]')
RELEASE=${RELEASE//[[:space:]]/}
RELEASE=${RELEASE%.}

DISTRIB=${DISTRIB:-$DISTRIB_ID}
DISTRIB=${DISTRIB:-$ID}
DISTRIB=$(echo "$DISTRIB" | tr '[:upper:]' '[:lower:]')

# Runner ubuntu-latest hiện là 26.04 "resolute", PPA chỉ phục vụ tới plucky
# (25.04). Giữ nguyên thì .deb mang +ubuntu~26.04 và không codename nào nhận.
case "$CODENAME" in
    buster|bullseye|bookworm|trixie|bionic|focal|jammy|noble|oracular|plucky) ;;
    resolute)
        echo "::warning::runner is $CODENAME (Ubuntu $RELEASE), PPA stops at plucky; publishing as plucky"
        CODENAME=plucky
        RELEASE=25.04
        ;;
    *)
        echo "::error::Unsupported codename $CODENAME (DISTRIB=$DISTRIB RELEASE=$RELEASE)"
        exit 1
        ;;
esac

env CODENAME $CODENAME
env RELEASE $RELEASE
env DISTRIB $DISTRIB
end_group

cd $source_dir

start_group "EOL archive fallback"
# Distro EOL: Ubuntu -> old-releases.ubuntu.com, Debian -> archive.debian.org.
#
# Vì sao phải sửa: php-* vẫn để deb.debian.org / archive.ubuntu.com, nên
# buster và oracular chết ngay ở apt update:
#   E: The repository 'http://deb.debian.org/debian buster Release'
#      does not have a Release file.
#   Error: The repository 'http://archive.ubuntu.com/ubuntu oracular Release'
#      does not have a Release file.
#   E: Unable to locate package build-essential
#
# Cách quyết định: chạy `apt-get update` thật rồi đọc lỗi của nó. KHÔNG probe
# `dists/<codename>/Release` — bullseye vẫn 200 trên deb.debian.org trong khi
# file .deb cụ thể 404 (đo 2026-12-14), probe sẽ bỏ sót.
#
# Tên suite security cũng khác nhau: buster dùng `buster/updates`,
# bullseye mới dùng `bullseye-security` (đo 2026-12-18, xem
# ductn-lar/src/build.sh). Không phải lúc nào cũng còn dữ liệu: buster main
# chỉ có libc6-dev 2.28-10+deb10u1, bản cũ hơn libc6 đã cài (deb10u3) trong
# image, nên mất suite security là apt báo
#   build-essential : Depends: libc6-dev but it is not going to be installed
#   E: Unable to correct problems, you have held broken packages.
switch_apt_to_archive() {
    local out suite

    case "$DISTRIB" in
        debian)
            # Debian: chuyển THẲNG cho buster/bullseye, không chờ apt báo lỗi.
            #
            # bullseye vẫn trả 200 cho deb.debian.org/debian/dists/bullseye/Release
            # (đo 2026-12-18) nên `apt-get update` KHÔNG báo gì; chỉ khi install
            # mới lộ:
            #   E: Failed to fetch http://deb.debian.org/debian-security/pool/
            #      updates/main/p/perl/perl_5.32.1-4+deb11u5_amd64.deb  404
            #   E: Unable to fetch some archives, maybe run apt-get update or
            #      try with --fix-missing?
            # (run 50278442408, php-sqlsrv on debian-11). Vì vậy trigger của
            # `apt-get update` bỏ sót bullseye. ductn-lar cũng chuyển thẳng
            # cho buster|bullseye.
            case "$CODENAME" in
                buster|bullseye) ;;
                *) return 0 ;;
            esac
            suite="$(case "$CODENAME" in buster) echo "$CODENAME/updates" ;; *) echo "$CODENAME-security" ;; esac)"
            echo "::warning::$CODENAME is past EOL; switching to archive.debian.org"
            for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
                [[ -f "$f" ]] || continue
                run_as_sudo sed -i \
                    -e 's|https\?://deb\.debian\.org/debian|http://archive.debian.org/debian|g' \
                    -e 's|https\?://security\.debian\.org/debian-security|http://archive.debian.org/debian-security|g' \
                    -e "s|/dists/$CODENAME/updates|/dists/$suite|g" \
                    -e "s|/dists/$CODENAME-security|/dists/$suite|g" \
                    -e "s| $CODENAME/updates| $suite|g" \
                    -e "s| $CODENAME-security| $suite|g" \
                    "$f" || true
            done
            echo "Acquire::Check-Valid-Until \"0\";" | run_as_sudo tee -a /etc/apt/apt.conf.d/99archive >/dev/null
            echo "Acquire::AllowInsecureRepositories \"true\";" | run_as_sudo tee -a /etc/apt/apt.conf.d/99archive >/dev/null
            echo "APT::Get::AllowUnauthenticated \"true\";" | run_as_sudo tee -a /etc/apt/apt.conf.d/99archive >/dev/null
            ;;
        ubuntu)
            out=$(run_as_sudo apt-get update 2>&1 || true)
            grep -qiE 'does not have a Release file|no longer has a Release|is not valid yet' <<<"$out" || return 0
            echo "::warning::$CODENAME is no longer on archive.ubuntu.com; switching to old-releases.ubuntu.com"
            for f in /etc/apt/sources.list /etc/apt/sources.list.d/*.list /etc/apt/sources.list.d/*.sources; do
                [[ -f "$f" ]] || continue
                run_as_sudo sed -i \
                    -e 's|http://archive\.ubuntu\.com/ubuntu|http://old-releases.ubuntu.com/ubuntu|g' \
                    -e 's|http://security\.ubuntu\.com/ubuntu|http://old-releases.ubuntu.com/ubuntu|g' \
                    "$f" || true
            done
            ;;
        *)
            return 0
            ;;
    esac

    echo "--- sources after switch ---"
    grep -rhE '^(deb|URIs)' /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null | head -10 || true
}
switch_apt_to_archive
end_group

start_group "Install Build Dependencies"
APT_CONF_FILE=/etc/apt/apt.conf.d/50build-deb-action

cat | $SUDO tee "$APT_CONF_FILE" <<-EOF
APT::Get::Assume-Yes "yes";
APT::Install-Recommends "no";
Acquire::Languages "none";
quiet "yes";
EOF

# debconf has priority “required” and is indirectly depended on by some
# essential packages. It is reasonably safe to blindly assume it is installed.
printf "man-db man-db/auto-update boolean false\n" | $SUDO debconf-set-selections

$SUDO apt update
$SUDO apt-get install -y build-essential debhelper fakeroot gnupg reprepro wget curl git sudo vim locales lsb-release
$SUDO apt-get -y install lsb-release ca-certificates curl

[[ ! -f /usr/share/keyrings/microsoft-prod.gpg ]] && {
    [[ ! -f /etc/apt/trusted.gpg.d/microsoft.asc ]] && {
        curl -fsSL https://packages.microsoft.com/keys/microsoft.asc |
            $SUDO tee /etc/apt/trusted.gpg.d/microsoft.asc >/dev/null ||
            echo "Failed to download Microsoft key to /etc/apt/trusted.gpg.d/microsoft.asc"
    }

    [[ -f /etc/apt/trusted.gpg.d/microsoft.asc ]] && {
        cat /etc/apt/trusted.gpg.d/microsoft.asc |
            $SUDO gpg --dearmor -o /usr/share/keyrings/microsoft-prod.gpg ||
            echo "Failed to dearmor key from /etc/apt/trusted.gpg.d/microsoft.asc"
    } || {
        curl -fsSL https://packages.microsoft.com/keys/microsoft.asc |
            $SUDO gpg --dearmor -o /usr/share/keyrings/microsoft-prod.gpg ||
            echo "Failed to download and dearmor Microsoft key to /usr/share/keyrings/microsoft-prod.gpg"
    }
}

[[ ! -f /etc/apt/sources.list.d/prod.list ]] &&
    ! grep -q 'https://packages.microsoft.com' /etc/apt/sources.list /etc/apt/sources.list.d/* &&
    echo https://packages.microsoft.com/config/$DISTRIB/$RELEASE/prod.list &&
    curl -fsSL https://packages.microsoft.com/config/$DISTRIB/$RELEASE/prod.list |
    $SUDO tee /etc/apt/sources.list.d/prod.list >/dev/null

# add repository for install missing depends
#
# PHẢI kiểm tra repo có tồn tại cho codename này không rồi mới thêm. Thêm mà
# không có thì apt update báo:
#   E: The repository 'https://ppa.launchpadcontent.net/ondrej/php/ubuntu
#      plucky Release' does not have a Release file.
# và mỗi lần apt install sau đó đều nhiễu; đo 2026-12-18: ondrej/php có
# bionic..noble + resolute nhưng KHÔNG có oracular/plucky; sury có
# bullseye..trixie nhưng KHÔNG có buster.
#
# Không có repo đó thì vẫn build được vì dh-php/php-all-dev/php-pear có sẵn
# trong main/universe của chính Ubuntu/Debian (đã kiểm chứng cho buster, jammy,
# noble, plucky, oracular).
#
# KHÔNG đủ nếu chỉ probe Release. Đo 2026-12-18: sury.org bỏ hẳn bản build
# Debian 11 khỏi pool nhưng VẪN để lại dists/bullseye (index còn, 2491 package,
# Release 200) — mọi file .deb trỏ tới đều 404:
#   E: Failed to fetch https://packages.sury.org/php/pool/main/p/php-defaults/
#      php-common_101+0~20261021.78+debian11~1.gbp53f25f_all.deb  404
#   E: Unable to fetch some archives
# (run 50288124794/50293807827, php-sqlsrv on debian-11). Kiểm bằng `ls-lR.xz`
# của họ: 0 entry nào còn chữ "debian11" (debian12/13/ubuntu còn ~6850 mỗi
# loại).
#
# Vì vậy probe phải kiểm chính file gói đầu tiên trong index: lấy Filename
# của package có mặt, rồi tải thử. Index 200 + file 404 => repo chết bán phần.
repo_pool_alive() {
    local dists_url=$1
    local base idx f
    # Filename trong Packages tính từ GỐC repo, không phải từ dists/:
    #   https://packages.sury.org/php/dists/bullseye + pool/main/... => 404
    #   https://packages.sury.org/php + pool/main/...          => 200
    base="${dists_url%/dists/*}"
    # Packages (không nén) hoặc Packages.gz (phải gunzip; trả về byte nhị phân
    # nếu không giải nén, awk sẽ không đọc được - đo trên ondrej PPA).
    for f in main/binary-amd64/Packages main/binary-amd64/Packages.gz; do
        if [[ "$f" == *.gz ]]; then
            idx=$(curl -fsL --max-time 30 "$dists_url/$f" 2>/dev/null | gzip -dc 2>/dev/null) || continue
        else
            idx=$(curl -fsL --max-time 30 "$dists_url/$f" 2>/dev/null) || continue
        fi
        # Phải probe gói PHP, KHÔNG phải Filename đầu tiên: gói đầu tiên là
        # debsuryorg-archive-keyring (không phụ thuộc distro) nên vẫn 200 dù
        # repo đã chết cho bullseye - đo 2026-12-18.
        f=$(printf '%s\n' "$idx" | awk '/^Package: php-common$/{p=1} p&&/^Filename:/{print $2; exit}')
        [[ -n "$f" ]] || f=$(printf '%s\n' "$idx" | awk '/^Filename:/{print $2}' | head -1)
        [[ -n "$f" ]] || continue
        if curl -fs -o /dev/null --max-time 30 "$base/$f"; then
            return 0
        fi
        return 1
    done
    return 1
}

if [[ $DISTRIB == "ubuntu" ]]; then
    if curl -fs -o /dev/null --max-time 20 \
        "https://ppa.launchpadcontent.net/ondrej/php/ubuntu/dists/$CODENAME/Release" &&
        repo_pool_alive "https://ppa.launchpadcontent.net/ondrej/php/ubuntu/dists/$CODENAME"; then
        $SUDO apt install -y software-properties-common
        $SUDO add-apt-repository ppa:ondrej/php -y
    else
        echo "::warning::ppa:ondrej/php unusable for $CODENAME (no Release or pool 404); using distro php packages instead"
    fi
elif [[ $DISTRIB == "debian" ]]; then
    if curl -fs -o /dev/null --max-time 20 \
        "https://packages.sury.org/php/dists/$CODENAME/Release" &&
        repo_pool_alive "https://packages.sury.org/php/dists/$CODENAME"; then
        ${SUDO} curl -sSLo /tmp/debsuryorg-archive-keyring.deb https://packages.sury.org/debsuryorg-archive-keyring.deb
        ${SUDO} dpkg -i /tmp/debsuryorg-archive-keyring.deb
        echo "deb [signed-by=/usr/share/keyrings/deb.sury.org-php.gpg] https://packages.sury.org/php/ $CODENAME main" |
            $SUDO tee /etc/apt/sources.list.d/php.list >/dev/null
    else
        echo "::warning::sury.org unusable for $CODENAME (no Release or pool 404); using distro php packages instead"
    fi
fi

$SUDO apt update || true
# In theory, explicitly installing dpkg-dev would not be necessary. `apt-get
# build-dep` will *always* install build-essential which depends on dpkg-dev.
# But let’s be explicit here.
# shellcheck disable=SC2086
$SUDO apt install -y debhelper-compat dpkg-dev libdpkg-perl dput tree devscripts libdistro-info-perl
$SUDO apt install -y unixodbc-dev php-pear
$SUDO apt install -y dh-php php-all-dev
$SUDO apt install $INPUT_APT_OPTS -- $INPUT_EXTRA_BUILD_DEPS

# shellcheck disable=SC2086
cat $controlin | tee $control
$SUDO apt build-dep $INPUT_APT_OPTS -- "$source_dir" || true
end_group

start_group "GPG/SSH Configuration"
if ! gpg --list-keys --with-colons | grep -q "fpr"; then
    echo "$GPG_KEY====" | tr -d '\n' | fold -w 4 | sed '$ d' | tr -d '\n' | fold -w 76 | base64 -di | gpg --batch --import || true
fi

#!/bin/bash

# Lấy danh sách tất cả GPG key IDs
KEYS=$(gpg --list-secret-keys --keyid-format=long | awk '/sec/{print $2}' | cut -d'/' -f2)

# Lặp qua từng key và chỉnh sửa
for KEY in $KEYS; do
    # `expire 0 / save` KHÔNG phải no-op: nó ký lại binding (uid self-sig
    # 0x13 + subkey binding 0x18) theo thời gian hiện tại. APT Debian 13
    # dùng sqv (Sequoia), đòi binding phải có hiệu lực TẠI thời điểm chữ ký
    # InRelease:
    #   Signing key on C8BD5D6C... is not bound:
    #     No binding signature at time 2026-12-14T03:19:15Z
    # Nên ký lại tại một mốc CỐ ĐỊNH = max(uid binding, created+1), để key
    # giữ nguyên binding qua mọi lần build. Sớm hơn uid binding thì gpg từ
    # chối (không backdate được); bằng đúng thời điểm tạo key thì gpg báo
    # `Time conflict`.
    target_ts=$(gpg --with-colons --list-secret-keys "$KEY" 2>/dev/null |
        awk -F: '
          $1 == "sec" || $1 == "ssb" { if ($6 + 1 > t) t = $6 + 1 }
          $1 == "uid" { if ($6 > t) t = $6 }
          END { print t }
        ')

    if [ -n "$target_ts" ]; then
        echo "Ký lại expire tại mốc ổn định: $target_ts"

        # Cập nhật expiration date của subkey
        gpg --batch --faked-system-time "${target_ts}!" --command-fd 0 --edit-key "$KEY" <<EOF || true
key 1
expire
0
save
EOF

        # Cập nhật expiration date của key chính
        gpg --batch --faked-system-time "${target_ts}!" --command-fd 0 --edit-key "$KEY" <<EOF || true
expire
0
save
EOF
    else
        echo "Không đọc được mốc ký lại của $KEY — bỏ qua expire."
    fi

    # Đặt key thành Ultimate Trust
    gpg --batch --command-fd 0 --edit-key "$KEY" <<EOF
trust
5
save
EOF
done

if gpg --list-secret-keys --keyid-format=long | grep -q "sec"; then
    export DEB_SIGN_KEYID=$(gpg --list-keys --with-colons --fingerprint | awk -F: '/fpr:/ {print $10; exit}')
fi
gpg --list-secret-keys --keyid-format=long
end_group

start_group "extract package source"

# Doc module-specific source config
if [[ -f "$debian_dir/$module/source" ]]; then
    source "$debian_dir/$module/source"
fi

if [[ -n "$SOURCE_URL" ]]; then
    # Extract owner/repo from SOURCE_URL (e.g., https://github.com/diepxuan/runkit7.git)
    _repo_path=$(echo "$SOURCE_URL" | sed 's|https://github.com/||;s|\.git$||')
    _repo_owner=$(echo "$_repo_path" | cut -d '/' -f1)
    _repo_project=$(echo "$_repo_path" | cut -d '/' -f2)

    # Get latest release version (similar to pecl search)
    #
    # API này KHÔNG xác thực (60 request/giờ/IP) và runner dùng chung IP nên
    # dễ hết hạn mức: lúc đó câu trả lời là {"message":"API rate limit..."},
    # grep không ra tag_name, stability rỗng, curl tải về trang 404 rồi
    # `tar xvzf` chết:
    #   gzip: stdin: not in gzip format
    #   tar: Child returned status 1
    # đã gặp ở run 50278442408, php-runkit7 trên ubuntu-22.04 (các distro
    # khác cùng script lại pass, vì request đó không bị chặn).
    #
    # Vì vậy: nếu không lấy được tag hoặc file tải về không giải được thì
    # fallback sang clone đúng SOURCE_BRANCH - luôn có, không phụ thuộc API.
    stability=$(curl -s "https://api.github.com/repos/${_repo_owner}/${_repo_project}/releases/latest" |
        grep -o '"tag_name": *"[^"]*"' | cut -d '"' -f4 || true)

    if [[ -n "$stability" ]]; then
        package_dist="${_repo_project}-${stability}.tgz"
        curl -sL "https://github.com/${_repo_owner}/${_repo_project}/releases/download/${stability}/${package_dist}" -o "$source_dir/${package_dist}"
    fi

    # Extract tarball if it really is gzip; otherwise git clone.
    #
    # Chỗ này phải tạo ra thư mục đúng tên "<name>-<release>" đọc từ
    # package.xml, vì dh-php (pkg-pecl.mk) làm:
    #   PECL_SOURCE_<ver> := <package/name>-<package/version/release>
    #   cp -a $(PECL_SOURCE_<ver>) build-<ver>
    # nên tên thư mục khác đi thì `cp -a` không tìm thấy và build chết.
    if [[ -n "${package_dist:-}" && -f "$source_dir/$package_dist" ]] && gzip -t "$source_dir/$package_dist" 2>/dev/null; then
        tar xvzf "$source_dir/$package_dist" -C "$source_dir"
    else
        echo "::warning::Release asset unavailable (API rate limit or missing); cloning ${SOURCE_URL} ($SOURCE_BRANCH)"
        rm -f "$source_dir/${package_dist:-nonexistent}"
        _tmp_clone="$source_dir/.clone-src"
        rm -rf "$_tmp_clone"
        git clone --depth=1 --branch "${SOURCE_BRANCH:-main}" "$SOURCE_URL" "$_tmp_clone"
        # Dùng php để đọc package.xml: chắc chắn có (build cần php), còn xml2
        # chỉ tới cùng gói dh-php và có thể thiếu trên một số distro.
        if [[ -f "$_tmp_clone/package.xml" ]]; then
            _xml_name=$(php -r 'echo simplexml_load_file($argv[1])->name;' "$_tmp_clone/package.xml" 2>/dev/null || true)
            _xml_rel=$(php -r 'echo simplexml_load_file($argv[1])->version->release;' "$_tmp_clone/package.xml" 2>/dev/null || true)
            package_clog=$(php -r 'echo simplexml_load_file($argv[1])->notes;' "$_tmp_clone/package.xml" 2>/dev/null || true)
        fi
        # Không có package.xml thì dùng tên repo/vers 0 — nhưng khi đó dh-php
        # cũng không xác định được PECL_SOURCE, build sẽ lộ ra ngay.
        _xml_name=${_xml_name:-$_repo_project}
        _xml_rel=${_xml_rel:-0.0.0}
        _src_dirname="${_xml_name}-${_xml_rel}"
        mv "$_tmp_clone" "$source_dir/$_src_dirname"
        package_dist="${_src_dirname}.tgz"
        SOURCE_CLONED="$source_dir/$_src_dirname"

        # dh-php (pkg-pecl.mk) tìm package.xml NGAY tại thư mục build:
        #   PACKAGE_XML_<ver> := $(word 1,$(wildcard package-<ver>.xml \
        #                          package-<basename>.xml package.xml))
        # Tarball của GitHub để package.xml ở gốc $source_dir (cùng cấp với
        # runkit7-<ver>/), còn bản clone thì chỉ có ở trong thư mục repo.
        # Thiếu file ở gốc thì PACKAGE_XML rỗng -> PECL_SOURCE=undefined ->
        #   cp -a undefined build-7.2
        #   make: *** [/usr/share/dh-php/pkg-pecl.mk:113: configure-7.2-stamp] Error 1
        # (run 50293807827, php-runkit7 trên ubuntu-22.04 - lần đầu nhánh
        # fallback chạy thật). Chép lên gốc cho khớp layout tarball.
        cp "$SOURCE_CLONED/package.xml" "$source_dir/package.xml"
    fi

    # Read changelog notes. Trong tarball, package.xml nằm ở $source_dir; với
    # nhánh clone fallback nó nằm trong thư mục nguồn vừa tạo — nên ưu tiên
    # đọc từ đó, nếu không thì package_clog rỗng và dch nhận message rỗng.
    if [[ -n "${SOURCE_CLONED:-}" ]]; then
        _xml="$SOURCE_CLONED/package.xml"
    else
        _xml="$source_dir/package.xml"
    fi
    package_clog=$(php -r 'echo (is_file($argv[1]) ? simplexml_load_file($argv[1])->notes : "");' "$_xml" 2>/dev/null)
else
    # Lấy version mới nhất. KHÔNG chỉ dựa vào `pecl search`: output của nó
    # không ổn định và đã rỗng giữa chừng, khiến lệnh sau thành
    # `pecl download sqlsrv-`:
    #   parsePackageName(): "" is neither a valid version nor a valid state in "sqlsrv-"
    #   invalid package name/package file "sqlsrv-"
    #   download failed
    #   ##[error]Process completed with exit code 1.
    # (run 50315444159, php-sqlsrv on debian-11 — cùng script pass ở run trước.)
    #
    # pecl.php.net có REST endpoint trả đúng một dòng version, ổn định hơn
    # nhiều; thử nó trước, rồi mới tới `pecl search`.
    stability=$(curl -fs --max-time 30 "https://pecl.php.net/rest/r/${module}/latest.txt" 2>/dev/null | tr -d '[:space:]' || true)
    if [[ -z "$stability" ]]; then
        stability=$(pecl search $module 2>/dev/null | grep "^$module" | awk '{print $3}' | sed 's|[()]||g')
    fi
    if [[ -z "$stability" ]]; then
        echo "::error::Không xác định được version của $module (pecl REST và pecl search đều rỗng)"
        exit 1
    fi

    pecl download "$module-$stability"
    package_dist=$(ls | grep "$module" | head -n1)
    if [[ -z "$package_dist" ]]; then
        echo "::error::pecl download $module-$stability không tạo ra file nào"
        exit 1
    fi
    tar xvzf "$package_dist" -C "$source_dir"
    package_clog=$(php -r "echo simplexml_load_file('$source_dir/package.xml')->notes;" 2>/dev/null)
fi
end_group

start_group "view source"
echo $source_dir
ls -la $source_dir
echo $debian_dir
ls -la $debian_dir
end_group

_project=$(echo $project | sed 's|_|-|g')

start_group update control file
[[ -f $(realpath $debian_dir/$module/control.in) ]] &&
    cat $(realpath $debian_dir/$module/control.in) | tee $controlin
sed -i -e "s|_PROJECT_|$_project|g" $controlin
sed -i -e "s|_MODULE_|$module|g" $controlin
cat $controlin | tee $control
end_group

start_group create build files
cat | tee "$debian_dir/$module.ini" <<-EOF
; configuration for pecl $module module
; priority=20
extension=$module.so
EOF
cat | tee "$debian_dir/$_project.php" <<-EOF
mod debian/$module.ini
EOF
[[ -f "$debian_dir/$module/rules" ]] && cat "$debian_dir/$module/rules" >>"$rules"
[[ -f "$debian_dir/$module/php.ini" ]] && cat "$debian_dir/$module/php.ini" >>"$debian_dir/$module.ini"
# Khi clone fallback, package_dist="clone" nên đường dẫn theo tên tar không
# dùng được; lấy thư mục nguồn thực tế.
if [[ -n "${SOURCE_CLONED:-}" ]]; then
    _src_tree="$SOURCE_CLONED"
else
    _src_tree="$source_dir/${package_dist%.tgz}"
fi
[[ -f "$build_dir/$module.config.m4" ]] &&
    cat "$build_dir/$module.config.m4" |
    tee -a "$_src_tree/config.m4"
end_group

start_group Update Package Configuration in Changelog
release_tag=$(echo ${package_dist%.tgz} | cut -d '-' -f2)
# release_tag="$release_tag+$DISTRIB~$RELEASE"
# old_project=$(cat $changelog | head -n 1 | awk '{print $1}' | sed 's|[()]||g')
# old_release_tag=$(cat $changelog | head -n 1 | awk '{print $2}' | sed 's|[()]||g')
# old_codename_os=$(cat $changelog | head -n 1 | awk '{print $3}' | sed 's|;||g')

# sed -i -e "s|$old_project|$_project|g" $changelog
# sed -i -e "s|$old_release_tag|$release_tag|g" $changelog
# sed -i -e "s|$old_codename_os|$CODENAME|g" $changelog
# sed -i -e "s|<$email>  .*|<$email>  $timelog|g" $changelog
# dch -a $package_clog -m
dch --package $_project --newversion $release_tag+$DISTRIB~$RELEASE --distribution $CODENAME "$package_clog"
end_group

rm -rf "$control-e"
rm -rf "$controlin-e"
rm -rf "$changelog-e"

start_group Show log
echo $control
cat $control || true
echo $controlin
cat $controlin || true
echo $rules
cat $rules || true
end_group

start_group Show changelog
cat $changelog
end_group

start_group Show package changelog
echo $package_clog
end_group

start_group log GPG key before build
gpg --list-secret-keys --keyid-format=long
end_group

start_group Building package binary
dpkg-parsechangelog
# shellcheck disable=SC2086
dpkg-buildpackage --force-sign || dpkg-buildpackage --force-sign -d
# shellcheck disable=SC2086
dpkg-buildpackage --force-sign -S || dpkg-buildpackage --force-sign -S -d
end_group

start_group Move build artifacts
regex='^php.*(.deb|.ddeb|.buildinfo|.changes|.dsc|.tar.xz|.tar.gz|.tar.[[:alpha:]]+)$'
regex='.*(.deb|.ddeb|.buildinfo|.changes|.dsc|.tar.xz|.tar.gz|.tar.[[:alpha:]]+)$'
mkdir -p $dists_dir
while read -r file; do
    mv -vf "$source_dir/$file" "$dists_dir/" || true
done < <(ls $source_dir/ | grep -E $regex)

while read -r file; do
    mv -vf "$pwd_dir/$file" "$dists_dir/" || true
done < <(ls $pwd_dir/ | grep -E $regex)

ls -la $dists_dir
end_group

start_group "Publish Package to Launchpad (disabled)"
# dput lên Launchpad đang TẮT.
#
# Kênh publish hiện tại là reprepro trong diepxuan/.github (job `publish`),
# đọc .deb từ src/diepxuan/<module>/dists/. dput ở đây là đường cũ: mỗi lần
# build thành công vẫn đẩy source .changes lên ppa.launchpad.net, log thật:
#   Uploading to caothu91ppa (via ftp to ppa.launchpad.net):
#     Uploading php-sqlsrv_5.13.1+debian~12.dsc: done.
# Nó tạo ra một kênh publish song song ngoài ý muốn, và mất mạng/ftp là thêm
# một cách làm đỏ job dù package đã build xong.
#
# Bật lại bằng DPUT_ENABLED=true khi cần.
DPUT_ENABLED=${DPUT_ENABLED:-false}
if [[ "${DPUT_ENABLED}" != "true" ]]; then
    echo "dput is disabled (DPUT_ENABLED=${DPUT_ENABLED}); skipping Launchpad upload."
else
    cat | tee ~/.dput.cf <<-EOF
[caothu91ppa]
fqdn = ppa.launchpad.net
method = ftp
incoming = ~caothu91/ubuntu/ppa/
login = anonymous
allow_unsigned_uploads = 0
EOF
    while read -r package; do
        dput caothu91ppa "$dists_dir/$package" || true
    done < <(ls "$dists_dir" | grep -E '.*(_source.changes)$')
fi
end_group
