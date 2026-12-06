#!/bin/bash

# 用来恢复 blogs 环境

set -x

WD=$(pwd)

if [ -d "themes/archer" ] && [ ! "$(ls -A themes/archer)" ]; then
    git clone https://github.com/fi3ework/hexo-theme-archer.git themes/archer --depth=1
fi

if [ -f "themes/archer/_config.yml" ]; then
    mv themes/archer/_config.yml themes/archer/_config.yml.template
    if [ -d "backup" ]; then
        rm -r themes/archer/source/assets
        cp -r backup/assets themes/archer/source/assets
        rm -r themes/archer/source/avatar
        cp -r backup/avatar themes/archer/source/avatar
        rm -r themes/archer/source/intro
        cp -r backup/intro themes/archer/source/intro
    fi
fi

# latex 数学公式依赖
# 安装 pandox
PANDOX_V=3.6.3
PANDOX_ARCH=
if [ "$(uname -m)" == "aarch64" ]; then
    PANDOX_ARCH=arm64
elif [ "$(uname -m)" == "x86_64" ]; then
    PANDOX_ARCH=amd64
else
    echo "Unsupported architecture: $(uname -m)"
    exit 1
fi
INSTALLED=1
if dpkg-query -l | grep -q "pandoc"; then
    # 如果已经安装，检查版本号
    installed_version=$(dpkg-query -l | grep "pandoc" | awk '{print $3}')
    if [ "$installed_version" != "$PANDOX_V-1" ]; then
        INSTALLED=0
    fi
else
    INSTALLED=0
fi
if [ "$INSTALLED" == 0 ]; then
    cd /home
    wget https://github.com/jgm/pandoc/releases/download/$PANDOX_V/pandoc-$PANDOX_V-1-$PANDOX_ARCH.deb
    dpkg -i pandoc-$PANDOX_V-1-$PANDOX_ARCH.deb
    cd $WD
fi

npm ci --no-audit --no-fund

set +x
if [ -n "$(git status --porcelain 2>/dev/null)" ]; then
    echo "" >&2
    echo "WARNING: config.sh 执行后仓库仍有变更：" >&2
    git status --porcelain >&2
    echo "（若 themes/archer 出现在上面，说明 .gitmodules 的 ignore = all 没生效）" >&2
fi
