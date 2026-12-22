# syntax=docker/dockerfile:1

FROM ubuntu:noble
ENV DEBIAN_FRONTEND=noninteractive

SHELL ["bash", "-c"]

# Configure local ubuntu mirror as package source
## RUN \
##   sed -i -re 's|(http://)([^/]+.*)/|\1linux.mirrors.es.net/ubuntu|g' /etc/apt/sources.list.d/ubuntu.sources

# Install packages required for running the vivado installer
RUN <<EOF
    set -ex
    ln -fs /usr/share/zoneinfo/UTC /etc/localtime
    apt update -y
    apt upgrade -y

    apt install -y --no-install-recommends \
      ca-certificates \
      file \
      locales \
      lsb-release \
      net-tools \
      patch \
      unzip \
      wget

    locale-gen en_US.UTF-8
    update-locale LANG=en_US.UTF-8

    apt autoclean
    apt autoremove
    rm -rf /var/lib/apt/lists/*
EOF

# Set up the base address for where installer binaries are stored within ESnet's private network
#
# NOTE: This URL is NOT REACHABLE outside of ESnet's private network.  Non-ESnet users must follow
#       the instructions in the README.md file and download their own copies of the installers
#       directly from the AMD/Xilinx website and drop them into the vivado-installer directory
#
ARG DISPENSE_BASE_URL="https://dispense.es.net/Linux/xilinx"

# Install the Xilinx Vivado tools and updates in headless mode
# ENV var to help users to find the version of vivado that has been installed in this container
ENV VIVADO_BASE_VERSION=2026.2
ENV VIVADO_VERSION=${VIVADO_BASE_VERSION}
# Xilinx installer tar file originally from: https://www.xilinx.com/support/download.html
ARG VIVADO_INSTALLER="FPGAs_AdaptiveSoCs_Unified_SDI_${VIVADO_VERSION}_1109_1430.tar"
ARG VIVADO_UPDATE=""
# Installer config file
ARG VIVADO_INSTALLER_CONFIG="/vivado-installer/install_config_vivado.${VIVADO_VERSION}.txt"

COPY vivado-installer/ /vivado-installer/
RUN <<EOF
    set -ex -o pipefail

    df -h
    mkdir -p /vivado-installer/install
    if [ -e /vivado-installer/$VIVADO_INSTALLER ] ; then
      tar xf /vivado-installer/$VIVADO_INSTALLER --strip-components=1 -C /vivado-installer/install
    else
      wget -qO- $DISPENSE_BASE_URL/$VIVADO_INSTALLER | tar x --strip-components=1 -C /vivado-installer/install
    fi
    df -h
    du -bs /vivado-installer/install

    if [ ! -e ${VIVADO_INSTALLER_CONFIG} ] ; then
      _rc=0
      /vivado-installer/install/xsetup \
        -p 'Vivado' \
        -e 'Vivado Design Suite' \
        -b ConfigGen || _rc=$?
      if [ $_rc -ne 0 ] ; then
        echo "No installer configuration file was provided.  Generating a default one for you to modify."
        echo "-------------"
        cat /root/.Xilinx/install_config.txt
        echo "-------------"
        exit 1
      fi
    fi

    /vivado-installer/install/xsetup \
      --agree 3rdPartyEULA,XilinxEULA \
      --batch Install \
      --config ${VIVADO_INSTALLER_CONFIG}
    rm -r /vivado-installer/install

    if [ ! -z "$VIVADO_UPDATE" ] ; then
      mkdir -p /vivado-installer/update
      if [ -e /vivado-installer/$VIVADO_UPDATE ] ; then
        tar xf /vivado-installer/$VIVADO_UPDATE --strip-components=1 -C /vivado-installer/update
      else
        wget -qO- $DISPENSE_BASE_URL/$VIVADO_UPDATE | tar x --strip-components=1 -C /vivado-installer/update
      fi

      /vivado-installer/update/xsetup \
        --agree 3rdPartyEULA,XilinxEULA \
        --batch Update \
        --config ${VIVADO_INSTALLER_CONFIG}
      rm -r /vivado-installer/update
    fi

    rm -rf /vivado-installer
EOF

# Apply post-install patches to fix issues found on each OS release
# Common patches
#   * Disable workaround for X11 XSupportsLocale bug.  This workaround triggers additional requirements on the host
#     to have an entire suite of X11 related libraries installed even though we only use vivado in batch/tcl mode.
#     See: https://support.xilinx.com/s/article/62553?language=en_US
COPY patches/ /patches
RUN <<EOF
    set -ex

    if [ -e "/patches/ubuntu-$(lsb_release --short --release)-vivado-${VIVADO_VERSION}-postinstall.patch" ] ; then
      patch -p 1 < /patches/ubuntu-$(lsb_release --short --release)-vivado-${VIVADO_VERSION}-postinstall.patch
    fi

    if [ -e "/patches/vivado-${VIVADO_VERSION}-postinstall.patch" ] ; then
      patch -p 1 < /patches/vivado-${VIVADO_VERSION}-postinstall.patch
    fi
EOF

# Install specific packages required by esnet-smartnic build
RUN <<EOF
    set -ex
    apt update -y

    apt install -y --no-install-recommends \
      build-essential \
      git \
      jq \
      less \
      libconfig-dev \
      libpci-dev \
      libpixman-1-0 \
      libpng16-16 \
      libsmbios-c2 \
      libx11-6 \
      libyaml-dev \
      make \
      pax-utils \
      rsync \
      tcpdump \
      tshark \
      vim-tiny \
      wireshark-common \
      zip \
      zstd

    apt autoclean
    apt autoremove
    rm -rf /var/lib/apt/lists/*
EOF

# Setup a Python virtualenv for managing Python-based build tools/libraries
# separately from system packages.
ADD \
    --unpack=true \
    --chown=root:root \
    --checksum=sha256:5a360b0de092ddf4131f5313d0411b48c4e95e8107e40c3f8f2e9fcb636b3583 \
    https://releases.astral.sh/github/uv/releases/download/0.10.11/uv-x86_64-unknown-linux-gnu.tar.gz \
    /root

RUN <<EOF
    set -ex

    # Install a Python virtualenv manager.
    chown root:root /root/uv-x86_64-unknown-linux-gnu/*
    mv /root/uv-x86_64-unknown-linux-gnu/uv{,x} /usr/local/bin/.
    rm -r /root/uv-x86_64-unknown-linux-gnu

    # Create a new virtualenv for the root user.
    uv venv --directory / --no-project --no-config --clear
EOF

# Make sure the Python virtualenv is always active.
ENV VIRTUAL_ENV="/.venv"
ENV PATH="${VIRTUAL_ENV}/bin:${PATH}"

RUN uv pip install --no-cache \
    click \
    cmake \
    jinja2 \
    pyyaml \
    pyyaml-include \
    scapy \
    smbios \
    yq

# Reference: https://www.wireshark.org/docs/wsdg_html_chunked/wsluarm.html
RUN cat <<"EOF" >/usr/lib/x86_64-linux-gnu/wireshark/plugins/init.lua
-- Always allow lua scripts when running as the root user.
enable_lua = true
run_user_scripts_when_superuser = true
EOF

# Set up the container to pre-source the vivado environment
COPY ./entrypoint.sh /entrypoint.sh
ENTRYPOINT [ "/entrypoint.sh" ]

CMD ["/bin/bash", "-l"]
