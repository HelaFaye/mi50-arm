#!/usr/bin/env bash
# Shared by prepare-mi50-resolute-image.sh (image mode) and
# ci-build-mi50-resolute-image.sh (patch mode); both define fail and log.
#
# Retired kernel-patch workarounds. Armbian 3342199 removed both the
# rk3588-1301 HDMI 2.0 scrambling series (which needed the rk3588-1302 MI50
# build fix on 6.18.68) and the CAN "make echo skb freeing safe" patch (already
# in Linux 6.18.68 and later, previously shadowed by an empty user patch). On
# Linux 6.18.70 the 1302 fix would reference a connector field that no longer
# exists. Refuse an Armbian ref that still ships either patch, and remove only
# the exact files an earlier preparation staged; anything else is a local edit.

MI50_RETIRED_HDMI_FIX_NAME=rk3588-1302-mi50-drm-rockchip-dw-hdmi-qp-attach-hdmi-connector.patch
MI50_RETIRED_HDMI_FIX_SHA256=9286401141eaf09f5dd6d055b74a8bfbe04c0539ca47afd95a6a0a1b4c25170d
MI50_RETIRED_CAN_OVERRIDE_NAME=general-can-1-skb-make-echo-skb-freeing-safe-in-any-IRQ-contex.patch

# mi50_retire_kernel_userpatches ARMBIAN_CHECKOUT KERNEL_USERPATCH_DIR
mi50_retire_kernel_userpatches() {
    local armbian=$1 userdir=$2 retired_core hdmi can
    for retired_core in \
        rk3588-1301-drm-dw-hdmi-qp-HDMI-2.0-scrambling.patch \
        "$MI50_RETIRED_CAN_OVERRIDE_NAME"; do
        if [ -e "$armbian/patch/kernel/archive/rockchip64-6.18/$retired_core" ]; then
            fail "Selected Armbian ref still ships $retired_core; this MI50 pin set expects Armbian 3342199 or later with Linux 6.18.70. Re-review the kernel patch stack before using an older Armbian ref."
        fi
    done
    hdmi="$userdir/$MI50_RETIRED_HDMI_FIX_NAME"
    if [ -e "$hdmi" ] || [ -L "$hdmi" ]; then
        if [ ! -f "$hdmi" ] || [ -L "$hdmi" ] \
            || [ "$(sha256sum "$hdmi" | awk '{print $1}')" != "$MI50_RETIRED_HDMI_FIX_SHA256" ]; then
            fail "Existing $hdmi is not the exact retired MI50 HDMI build fix; inspect it before rebuilding."
        fi
        rm -f -- "$hdmi"
        log 'Removed the retired rk3588-1302 HDMI build fix staged by an earlier preparation.'
    fi
    can="$userdir/$MI50_RETIRED_CAN_OVERRIDE_NAME"
    if [ -e "$can" ] || [ -L "$can" ]; then
        if [ ! -f "$can" ] || [ -L "$can" ] || [ -s "$can" ]; then
            fail "Existing $can is not the empty override an earlier preparation staged; inspect it before rebuilding."
        fi
        rm -f -- "$can"
        log 'Removed the retired empty CAN patch override staged by an earlier preparation.'
    fi
}
