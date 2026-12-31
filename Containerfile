ARG KERNEL_VERSION
ARG KERNEL_REPO="https://github.com/torvalds/linux"
# Branch, tag or commit to build, e.g. master, v7.1, v7.2-rc3. master reproduces the
# previous behaviour of building whatever upstream HEAD is on build day
ARG KERNEL_REF="master"
ARG KERNEL_CONFIG="kernel-config-rockpro64"
ARG KERNEL_CONFIG_REPO="https://github.com/bbusse/linux-kernel-config"
ARG ZFS_REPO="https://github.com/openzfs/zfs"
# Branch or tag of OpenZFS to build into the kernel. master follows the
# kernel master the most closely
ARG ZFS_REF="master"
FROM gentoo/portage:latest AS portage
FROM gentoo/stage3:systemd AS build-deps

# Copy portage tree
COPY --from=portage /var/db/repos/gentoo /var/db/repos/gentoo
ADD make.conf /etc/portage/
Add package.accept_keywords /etc/portage/
Add package.unmask /etc/portage/

ARG KERNEL_VERSION
ARG KERNEL_REPO
ARG KERNEL_REF
ARG KERNEL_CONFIG
ARG KERNEL_CONFIG_REPO
ARG ZFS_REPO
ARG ZFS_REF

SHELL ["/bin/bash", "-c"]

# emerge build dependencies
# /dev/ptmx removed so pty allocation fails outright (ENOENT) and
# portage falls back to its pipe path, instead of partially succeeding
# then hitting an unhandled ENOSYS from termios under qemu-user (arm64
# builds on an x86 host). /dev is remounted fresh per RUN, so this has
# to happen in the same RUN as emerge, not a separate prior step.
# Combined with FEATURES=-pid-sandbox etc in make.conf (the documented
# fix for qemu-user chroots) since pid-sandbox is the likely cause of
# a previous indefinite hang here
RUN rm -f /dev/ptmx; \
    EXTRA_PKGS=""; \
    if [ "${KERNEL_CONFIG}" = "kernel-config-x230" ] || [ "${KERNEL_CONFIG}" = "kernel-config-x201" ]; then \
        EXTRA_PKGS="sys-firmware/intel-microcode"; \
    fi; \
    emerge -qv sys-libs/binutils-libs \
               dev-build/autoconf \
               dev-build/automake \
               dev-build/libtool \
               dev-vcs/git \
               virtual/libelf \
               dev-util/pahole \
               sys-devel/bc \
               sys-kernel/linux-firmware \
               net-wireless/wireless-regdb \
               net-misc/wget \
               ${EXTRA_PKGS} 2>&1 | cat; \
               exit ${PIPESTATUS[0]}
# Fetch Bluetooth firmware (BCM4345C0) for the AP6255 on the rockpro64 and
# the CYW43455 on the Pi 4, linux-firmware has neither. For the rockpro64
# also the wifi NVRAM: linux-firmware carries the 43455 wifi firmware and
# CLM blob but no generic NVRAM, brcmfmac asks for the board specific
# brcmfmac43455-sdio.pine64,rockpro64.txt first and falls back to this one.
# The Pi 4 NVRAM is in linux-firmware under the name brcmfmac asks for
RUN if [ "${KERNEL_CONFIG}" = "kernel-config-rockpro64" ] || [ "${KERNEL_CONFIG}" = "kernel-config-rpi4" ] || [ "${KERNEL_CONFIG}" = "kernel-config-rpi3" ]; then \
        mkdir -p /lib/firmware/brcm && \
        wget -q -O /lib/firmware/brcm/BCM4345C0.hcd \
            https://raw.githubusercontent.com/armbian/firmware/master/BCM4345C0.hcd && \
        echo "8bbf245399e66f68304ba0f9185159dd1d557c48b534f2e7be75e2e0f4cb4a9a  /lib/firmware/brcm/BCM4345C0.hcd" \
            | sha256sum -c - && \
        ls -l /lib/firmware/brcm/brcmfmac43455-sdio.bin /lib/firmware/brcm/brcmfmac43455-sdio.clm_blob; \
    fi; \
    if [ "${KERNEL_CONFIG}" = "kernel-config-rockpro64" ]; then \
        wget -q -O /lib/firmware/brcm/brcmfmac43455-sdio.txt \
            https://raw.githubusercontent.com/armbian/firmware/master/brcm/brcmfmac43455-sdio.txt && \
        echo "f434c3d64ceea0261459774c05093c374c4289e8c9be5f7013d4f9d1e47fd0cb  /lib/firmware/brcm/brcmfmac43455-sdio.txt" \
            | sha256sum -c -; \
    fi; \
    if [ "${KERNEL_CONFIG}" = "kernel-config-rpi4" ]; then \
        ls -l "/lib/firmware/brcm/brcmfmac43455-sdio.raspberrypi,4-model-b.txt"; \
    fi; \
    if [ "${KERNEL_CONFIG}" = "kernel-config-rpi3" ]; then \
        ls -l "/lib/firmware/brcm/brcmfmac43455-sdio.raspberrypi,3-model-b-plus.txt"; \
    fi
# KERNEL_VERSION is recorded here only so that a changed version busts the
# layer cache for this clone. image-builder derives it from upstream, so a
# master build re-clones when upstream moved, as the old git pull did
RUN mkdir -p /usr/src && \
    cd /usr/src && \
    echo "${KERNEL_REF} ${KERNEL_VERSION} ${ZFS_REF}" > kernel-ref && \
    if [[ "${KERNEL_REF}" =~ ^[0-9a-f]{40}$ ]]; then opt="--revision"; else opt="--branch"; fi && \
    git clone --depth 1 "${opt}" "${KERNEL_REF}" ${KERNEL_REPO} linux && \
    git clone --depth 1 --branch "${ZFS_REF}" ${ZFS_REPO} zfs

FROM build-deps AS builder
ARG KERNEL_VERSION
ARG KERNEL_REF
ARG KERNEL_CONFIG
ARG KERNEL_CONFIG_REPO
ENV KERNEL_VERSION=${KERNEL_VERSION}
ENV KERNEL_REF=${KERNEL_REF}
WORKDIR /usr/src/linux

# Out-of-tree patches per flavour, patches/<flavour>/*.patch, applied in
# name order. Boards get the kernel's own dtb beside the Image as
# dtb-<flavour>, which image-builder puts on the ESP with a devicetree
# line, so U-Boot's copy of the device tree is no longer what boots
COPY patches/ /usr/src/patches/
COPY zfs-builtin.sh /usr/src/

# Get configs, build kernel, create checksum. No git pull here: the clone
# above already checked out KERNEL_REF, and a tag checkout is detached
RUN git clone --depth 1 ${KERNEL_CONFIG_REPO} /usr/src/linux-kernel-config && \
    cp /usr/src/linux-kernel-config/${KERNEL_CONFIG} .config && \
    KERNEL_FLAVOUR="${KERNEL_CONFIG#kernel-config-}" && \
    for p in /usr/src/patches/"${KERNEL_FLAVOUR}"/*.patch; do \
        [ -e "${p}" ] || continue; \
        echo "Applying $(basename "${p}")"; \
        git apply "${p}" || exit 1; \
    done && \
    /usr/src/zfs-builtin.sh /usr/src/linux /usr/src/zfs && \
    make -j3 && \
    case "${KERNEL_FLAVOUR}" in \
    pine64) DTB="arch/arm64/boot/dts/allwinner/sun50i-a64-pine64-plus.dtb" ;; \
    rockpro64) DTB="arch/arm64/boot/dts/rockchip/rk3399-rockpro64.dtb" ;; \
    orangepi5-ultra) DTB="arch/arm64/boot/dts/rockchip/rk3588-orangepi-5-ultra.dtb" ;; \
    m2-pro) DTB="arch/arm64/boot/dts/apple/t6020-j414s.dtb" ;; \
    rpi3) DTB="arch/arm64/boot/dts/broadcom/bcm2837-rpi-3-b-plus.dtb" ;; \
    rpi4) DTB="arch/arm64/boot/dts/broadcom/bcm2711-rpi-4-b.dtb" ;; \
    *) DTB="" ;; \
    esac && \
    if [ -n "${DTB}" ]; then \
        cp "${DTB}" "dtb-${KERNEL_FLAVOUR}"; \
        sha384sum "dtb-${KERNEL_FLAVOUR}" > "dtb-${KERNEL_FLAVOUR}.sha384"; \
    fi && \
    if [ -f arch/x86/boot/bzImage ]; then \
        KERNEL_IMAGE_SRC="arch/x86/boot/bzImage"; \
        KERNEL_IMAGE_OUT="bzImage-${KERNEL_FLAVOUR}"; \
    elif [ -f arch/arm64/boot/Image ]; then \
        KERNEL_IMAGE_SRC="arch/arm64/boot/Image"; \
        KERNEL_IMAGE_OUT="Image-${KERNEL_FLAVOUR}"; \
    else \
        echo "Unknown kernel output format for ${KERNEL_FLAVOUR}" >&2; \
        exit 1; \
    fi && \
    mv "${KERNEL_IMAGE_SRC}" "${KERNEL_IMAGE_OUT}" && \
    sha384sum "${KERNEL_IMAGE_OUT}" > "${KERNEL_IMAGE_OUT}.sha384" && \
    make kernelversion > kernel-version

COPY entrypoint.sh /
ENTRYPOINT ["/entrypoint.sh"]
