# The Developer ID identity every packaging script signs with.
#
# Sourced, not duplicated: install_local.sh, bundle_and_sign.sh and
# make_release.sh all sign, and two copies of this default meant a signed app
# and an unsigned DMG could come from one release run if only one was edited.
#
# A stable identity is what keeps macOS from revoking the Screen Recording
# grant on every rebuild (TCC keys the grant to the code identity). Override
# with MACVNC_SIGN_IDENTITY for a fork with its own certificate.
IDENTITY="${MACVNC_SIGN_IDENTITY:-Developer ID Application: Aleksandr Prilipko (GZL949D756)}"
