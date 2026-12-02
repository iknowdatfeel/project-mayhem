include $(TOPDIR)/rules.mk

PKG_NAME:=mayhem
PKG_VERSION:=$(if $(MAYHEM_VERSION),$(subst -,.,$(subst -exp.,_pre,$(MAYHEM_VERSION))),0.1.0)
PKG_RELEASE:=1

PKG_LICENSE:=MIT
PKG_LICENSE_FILES:=LICENSE
PKG_MAINTAINER:=Ivan <antonov.vnch@gmail.com>

include $(INCLUDE_DIR)/package.mk

define Package/mayhem
  SECTION:=net
  CATEGORY:=Network
  TITLE:=Xray-based traffic routing
  URL:=https://github.com/$(if $(MAYHEM_REPO),$(MAYHEM_REPO),iknowdatfeel/project-mayhem)
  DEPENDS:=+ucode +ucode-mod-fs +ucode-mod-uci +kmod-nft-tproxy +ca-bundle +unzip +curl
  PKGARCH:=all
endef

define Package/mayhem/description
  Routes LAN traffic through Xray by sections and lists. xray itself is
  downloaded from the official XTLS releases with `mayhem xray-install`.
endef

define Package/mayhem/conffiles
/etc/config/mayhem
endef

define Build/Compile
endef

define Package/mayhem/install
	$(INSTALL_DIR) $(1)/etc/config $(1)/etc/init.d $(1)/etc/uci-defaults $(1)/usr/bin $(1)/usr/libexec/mayhem
	$(INSTALL_DIR) $(1)/usr/share/mayhem $(1)/usr/share/ucode/mayhem $(1)/lib/upgrade/keep.d
	$(INSTALL_CONF) ./files/etc/config/mayhem $(1)/etc/config/mayhem
	$(INSTALL_DATA) ./files/etc/config/mayhem $(1)/usr/share/mayhem/defaults.conf
	$(INSTALL_BIN) ./files/etc/init.d/mayhem $(1)/etc/init.d/mayhem
	$(INSTALL_BIN) ./files/etc/init.d/mayhem-hold $(1)/etc/init.d/mayhem-hold
	$(INSTALL_BIN) ./files/usr/bin/mayhem $(1)/usr/bin/mayhem
	$(INSTALL_BIN) ./files/etc/uci-defaults/90-mayhem $(1)/etc/uci-defaults/90-mayhem
	$(INSTALL_BIN) ./files/usr/libexec/mayhem/xray-run $(1)/usr/libexec/mayhem/xray-run
	$(INSTALL_BIN) ./files/usr/libexec/mayhem/scheduler $(1)/usr/libexec/mayhem/scheduler
	$(INSTALL_DATA) ./files/usr/share/mayhem/*.sh $(1)/usr/share/mayhem/
	$(INSTALL_DATA) ./files/usr/share/mayhem/*.uc $(1)/usr/share/mayhem/
	$(INSTALL_DATA) ./files/usr/share/ucode/mayhem/*.uc $(1)/usr/share/ucode/mayhem/
	$(INSTALL_DATA) ./files/lib/upgrade/keep.d/mayhem $(1)/lib/upgrade/keep.d/mayhem
	$(SED) 's/__MAYHEM_VERSION__/$(PKG_VERSION)/' $(1)/usr/share/mayhem/const.sh
endef

# The xray this version pins, also when the package is installed or updated
# by apk or opkg directly (the installer and "mayhem self-update" run it as
# well; the lock of xray-install makes them one install, the second finds the
# version in place). In the background, in a session of its own: the
# download takes a while, and it waits until the package manager is done
# (xray-install may restart the service). Its words go to the system log.
define Package/mayhem/postinst
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
job='i=0; while pidof apk opkg >/dev/null 2>&1 && [ $$i -lt 600 ]; do sleep 2; i=$$((i + 2)); done
/usr/bin/mayhem xray-install 2>&1 | logger -t mayhem'
if command -v setsid >/dev/null 2>&1; then
	setsid sh -c "$$job" </dev/null >/dev/null 2>&1 &
else
	( sh -c "$$job" </dev/null >/dev/null 2>&1 & )
fi
exit 0
endef

define Package/mayhem/prerm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
# opkg runs it for an update too (PKG_UPGRADE=1): default_prerm stops the
# service then, the autostart and the kill switch's hold stay.
[ "$${PKG_UPGRADE}" = 1 ] && exit 0
/etc/init.d/mayhem stop >/dev/null 2>&1
/etc/init.d/mayhem disable >/dev/null 2>&1
# Removed, not upgraded: the kill switch no longer holds the traffic.
if [ "$$1" != upgrade ]; then
	/etc/init.d/mayhem-hold disable >/dev/null 2>&1
	sh -c '. /usr/share/mayhem/lib.sh; mayhem_hold_release' >/dev/null 2>&1
fi
exit 0
endef

define Package/mayhem/postrm
#!/bin/sh
[ -n "$${IPKG_INSTROOT}" ] && exit 0
# An update (opkg, PKG_UPGRADE=1) keeps xray, the run directory and BBR.
[ "$${PKG_UPGRADE}" = 1 ] && exit 0
rm -f /usr/libexec/mayhem/xray
rm -rf /var/run/mayhem
# TCP back to what the firmware had before (BBR was Mayhem's): kept in the
# file as "# was: NAME" by mayhem bbr; cubic when it is not there.
if [ -f /etc/sysctl.d/12-mayhem-bbr.conf ]; then
	was="$$(sed -n 's/^# was: \([a-z0-9_]*\)$$/\1/p' /etc/sysctl.d/12-mayhem-bbr.conf | head -n 1)"
	rm -f /etc/sysctl.d/12-mayhem-bbr.conf
	sysctl -w net.ipv4.tcp_congestion_control="$${was:-cubic}" >/dev/null 2>&1
fi
exit 0
endef

$(eval $(call BuildPackage,mayhem))
