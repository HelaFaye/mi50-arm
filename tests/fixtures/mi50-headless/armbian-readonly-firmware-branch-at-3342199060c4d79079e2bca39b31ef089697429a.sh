# Exact declaration from armbian/build 3342199060c4d79079e2bca39b31ef089697429a:
# lib/functions/configuration/main-config.sh, before source_family_config_and_arch().
declare -g -r ARMBIAN_FIRMWARE_BRANCH="${ARMBIAN_FIRMWARE_BRANCH:-"branch:${ARMBIAN_FIRMWARE_GIT_BRANCH:-master}"}"
