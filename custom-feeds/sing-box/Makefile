# sing-box package definition using the official upstream prebuilt Linux musl
# release binary (aarch64). This avoids compiling Go/sing-box in the source
# build; the OpenWrt 25.12 feed ships an older version while HomeProxy needs >= 1.14.
include $(TOPDIR)/rules.mk

PKG_NAME:=sing-box
PKG_VERSION:=1.14.13
PKG_RELEASE:=1

PKG_SOURCE:=$(PKG_NAME)-$(PKG_VERSION)-linux-arm64-musl.tar.gz
PKG_SOURCE_URL:=https://github.com/SagerNet/sing-box/releases/download/v$(PKG_VERSION)
PKG_HASH:=8ce379c657fb5122ca6bc1482064908913c44bebb289b3f993f2371e387300fd
# The upstream archive extracts to sing-box-<version>-linux-arm64-musl/.
PKG_BUILD_DIR:=$(BUILD_DIR)/$(PKG_NAME)-$(PKG_VERSION)-linux-arm64-musl

PKG_LICENSE:=GPL-3.0-or-later
PKG_MAINTAINER:=Van Waholtz <brvphoenix@gmail.com>
PKG_BUILD_PARALLEL:=1

include $(INCLUDE_DIR)/package.mk

define Package/sing-box
  SECTION:=net
  CATEGORY:=Network
  TITLE:=The universal proxy platform (official musl release)
  URL:=https://sing-box.sagernet.org
  DEPENDS:=+ca-bundle +kmod-inet-diag +kmod-tun
  USERID:=sing-box=5566:sing-box=5566
endef

define Package/sing-box/description
  Official upstream sing-box Linux arm64 musl release binary packaged for
  OpenWrt with the standard service files and runtime kernel dependencies.
endef

define Build/Compile
endef

define Package/sing-box/conffiles
/etc/config/sing-box
/etc/sing-box/
endef

define Package/sing-box/install
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/sing-box $(1)/usr/bin/sing-box
	$(INSTALL_DIR) $(1)/etc/sing-box
	$(INSTALL_DATA) ./files/config.json $(1)/etc/sing-box/config.json
	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/sing-box.conf $(1)/etc/config/sing-box
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/sing-box.init $(1)/etc/init.d/sing-box
endef

$(eval $(call BuildPackage,sing-box))
