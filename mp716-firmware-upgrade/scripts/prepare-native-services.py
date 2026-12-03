"""Use OpenWrt's offline disabled-service argument for the MP716 managed VPN.

This patches two image delivery call sites and source/package dependencies in
the pinned build checkout.
No service is stopped or disabled on a running router, and stock init scripts and
their UCI configurations remain intact in the generated image.

The pinned gmpdh plugin links target libgmp.a but omits its source build
dependency. Add gmp to the source dependencies without selecting runtime libgmp.
Its downstream plugin constructor must use the strongSwan 6 version-export
macro, otherwise the loader rejects gmpdh before registering any DH groups.
Deliver the SHA256 and XCBC kernel algorithms advertised by the default ESP
proposal; userspace strongswan-mod-sha2 does not provide the kernel CryptoAPI.
"""
import argparse
from pathlib import Path

CALLS={
 'package/Makefile':'$(call prepare_rootfs,$(TARGET_DIR),$(TOPDIR)/files)',
 'include/image.mk':'$(call prepare_rootfs,$(mkfs_cur_target_dir),$(TOPDIR)/files)',
}
MKFS_CALL='$(STAGING_DIR_HOST)/bin/mksquashfs4 $(call mkfs_target_dir,$(1)) $@'
MP716_MKFS_CALL='python3 $(SCRIPT_DIR)/mp716-squashfs.py '+MKFS_CALL
STRONGSWAN_MAKEFILE='feeds/packages/net/strongswan/Makefile'
STRONGSWAN_GMPDH_PATCH='feeds/packages/net/strongswan/patches/0904-gmpdh-Plugin-that-implements-gmp-DH-functions-in-an-.patch'
STRONGSWAN_HASH='e518e34e159514f4c6ba80d1f926cb151e0dd4e3a1d94213171234b8b9ae6f55'
OPENVPN_HASH='3ab8f48fd6c26d49ba2333a092433949afdb5c85c0e6a1ff265784fbc04a2463'
JANSSON_HASH='979210eaffdffbcf54cfc34d047fccde13f21b529a381df26db871d886f729a4'
JANSSON_PATCH=Path('package/libs/jansson/patches/910-mp716-public-symbols.patch')
GMPDH_SOURCE_MARKER='+++ b/src/libstrongswan/plugins/gmpdh/gmpdh_plugin.c\n'
GMPDH_CONSTRUCTOR_FROM='+plugin_t *gmpdh_plugin_create()\n'
GMPDH_CONSTRUCTOR_TO='+PLUGIN_DEFINE(gmpdh)\n'
CRYPTO_DEPENDS_FROM='\t+kmod-crypto-sha1 \\\n\t+kmod-ipsec +kmod-ipsec4 +IPV6:kmod-ipsec6\n'
CRYPTO_DEPENDS_TO='\t+kmod-crypto-sha1 \\\n\t+kmod-crypto-sha256 +kmod-crypto-xcbc \\\n\t+kmod-ipsec +kmod-ipsec4 +IPV6:kmod-ipsec6\n'

def replace_pinned(body,old,new,label):
    if body.count(new)==1 and body.count(old)==0:return body
    if body.count(old)!=1 or body.count(new)!=0:raise ValueError('Unexpected pinned '+label)
    return body.replace(old,new)
def prepare(tree, *, without_ipsec=False):
    rootfs=(tree/'include/rootfs.mk').read_text()
    if ' $(3) ' not in rootfs or '$$script disable' not in rootfs:
        raise ValueError('Pinned rootfs service-disable API is missing')
    updates=[]
    for name,old in CALLS.items():
        p=tree/name;body=p.read_text();new=old[:-1]+',$(MP716_DISABLED_SERVICES))'
        original=body
        body=replace_pinned(body,old,new,'rootfs call: '+name)
        if name == 'include/image.mk':
            if body.count(MKFS_CALL) != 1:
                raise ValueError('Unexpected pinned SquashFS build call')
            if MP716_MKFS_CALL not in body:
                body = body.replace(MKFS_CALL, MP716_MKFS_CALL)
        if body!=original:updates.append((p,body))
    if not without_ipsec:
        p=tree/STRONGSWAN_MAKEFILE;body=p.read_text();original=body
        if 'PKG_VERSION:=6.0.7\n' not in body or 'PKG_HASH:='+STRONGSWAN_HASH+'\n' not in body:
            raise ValueError('Unexpected pinned strongswan source version or hash')
        old='PKG_BUILD_DEPENDS:=python3/host\n'
        new='PKG_BUILD_DEPENDS:=gmp python3/host\n'
        body=replace_pinned(body,old,new,'strongswan build dependencies')
        body=replace_pinned(body,CRYPTO_DEPENDS_FROM,CRYPTO_DEPENDS_TO,'strongswan crypto dependencies')
        body=replace_pinned(body,'PKG_RELEASE:=1\n',
            'PKG_RELEASE:=2\nPKG_BUILD_FLAGS:=gc-sections lto\n','strongswan optimized release')
        if body!=original:updates.append((p,body))
        p=tree/STRONGSWAN_GMPDH_PATCH;body=p.read_text();original=body
        if body.count(GMPDH_SOURCE_MARKER)!=1:
            raise ValueError('Unexpected pinned strongswan gmpdh source patch')
        body=replace_pinned(body,GMPDH_CONSTRUCTOR_FROM,GMPDH_CONSTRUCTOR_TO,'strongswan gmpdh plugin ABI')
        if body!=original:updates.append((p,body))
    # The target's CMake build exports private functions that autotools already hides.
    p=tree/'package/libs/jansson/Makefile';body=p.read_text();original=body
    if ('PKG_VERSION:=2.14.1\n' not in body or 'PKG_HASH:='+JANSSON_HASH+'\n' not in body
            or '  ABI_VERSION:=4\n' not in body):
        raise ValueError('Unexpected pinned jansson source version, hash or ABI')
    body=replace_pinned(body,'PKG_RELEASE:=1\n','PKG_RELEASE:=2\n','jansson package release')
    if body!=original:updates.append((p,body))
    p=tree/JANSSON_PATCH
    patch=(Path(__file__).resolve().parents[1]/'openwrt-overlay'/JANSSON_PATCH).read_text()
    if p.exists() and p.read_text()!=patch:
        raise ValueError('Unexpected existing jansson symbol patch')
    if not p.exists():updates.append((p,patch))
    p=tree/'feeds/packages/net/openvpn/Makefile';body=p.read_text();original=body
    if 'PKG_VERSION:=2.7.7\n' not in body or 'PKG_HASH:='+OPENVPN_HASH+'\n' not in body:
        raise ValueError('Unexpected pinned openvpn source version or hash')
    body=replace_pinned(body,'PKG_BUILD_FLAGS:=gc-sections\n',
        'PKG_BUILD_FLAGS:=gc-sections lto\n','openvpn build flags')
    body=replace_pinned(body,'PKG_RELEASE:=1\n','PKG_RELEASE:=2\n','openvpn optimized release')
    if body!=original:updates.append((p,body))
    for p,body in updates:
        p.parent.mkdir(parents=True,exist_ok=True)
        p.write_text(body,encoding='utf-8',newline='\n')
if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__);p.add_argument('tree',type=Path)
    p.add_argument('--without-ipsec', action='store_true', help='Skip legacy strongSwan package patches')
    args=p.parse_args()
    prepare(args.tree, without_ipsec=args.without_ipsec)
