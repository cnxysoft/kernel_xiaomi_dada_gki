# KMI 涓?OEM 妯″潡鍏煎鎬ц鏄?
杩欎唤鏂囨。瑙ｉ噴杩欎釜浠撳簱鍦ㄣ€岃鍘熷巶 `vendor_dlkm` / `system_dlkm` 妯″潡缁х画鍙敤銆嶈繖浠朵簨涓?鍋氫簡鍝簺鏀瑰姩锛屼互鍙?*涓轰粈涔堝繀椤昏繖涔堝仛**銆傛敼閰嶇疆涔嬪墠璇峰厛璇昏繖閲屻€?
## 鑳屾櫙

灏忕背 15锛坉ada锛夌殑鍑哄巶鍐呮牳鏄皬绫冲熀浜?**MiCode** 鑷繁浠ｇ爜鏍戠紪璇戠殑锛屼笉鏄?AOSP tag 鐨勪唬鐮併€?璁惧涓婄殑妯″潡锛坄vendor_dlkm`銆乣system_dlkm`锛夋槸閽堝閭ｆ５浠ｇ爜鏍戠紪璇戠殑銆?
鎴戜滑缂栬瘧鐨勫唴鏍告潵鑷?AOSP 瀹樻柟 tag `android15-6.6-2026-01_r37`锛?.6.118锛孠MI android15-8锛夈€?涓よ竟浠ｇ爜涓嶅悓锛屼細鍦ㄤ笁澶勪骇鐢熷啿绐侊細

| 鍐茬獊鐐?| 琛ㄧ幇 | 鏈粨搴撶殑澶勭悊 |
|---|---|---|
| **绗﹀彿 CRC** | 妯″潡鍔犺浇鏃舵姤 `disagrees about version of symbol xxx` | `patches/0001`锛氳烦杩?CRC 姣斿 |
| **vermagic** | 妯″潡鍔犺浇鏃舵姤 `Invalid module format` | 淇濇寔 `CONFIG_MODVERSIONS=y` 绛?token 涓庡師鍘備竴鑷?|
| **protected exports** | 妯″潡鍔犺浇鎶?`Protected symbol: xxx (err -13)`锛學iFi/钃濈墮鍏ㄥ簾 | 鍏虫帀 `CONFIG_MODULE_SIG_PROTECT` 骞跺垹闄?protected exports 鍒楄〃 |

## 1. 绗﹀彿 CRC锛氫负浠€涔堝繀椤昏烦杩?
`CONFIG_MODVERSIONS=y` 鏃讹紝鍐呮牳浼氫负姣忎釜瀵煎嚭绗﹀彿绠椾竴涓?CRC锛坓enksyms 瀵?*婧愮爜 token** 鍋氬搱甯岋級锛?妯″潡閲岃褰曚簡瀹冩湡鏈涚殑 CRC 鍊硷紝鍔犺浇鏃堕€愪釜姣斿銆?
瀹炴祴锛堣 `Re-s/Mi15-Droidspaces-Kernel` 鐨勭爺绌惰褰曪級锛氭妸鍘熷巶 `boot.img` 鐨?CRC 琛ㄥ拰
銆岀敤 AOSP tag 閲嶆柊缂栬瘧鍑烘潵鐨勫唴鏍搞€嶇殑 CRC 琛ㄥ姣旓紝**87.8% 鐨勫鍑虹鍙?CRC 涓嶄竴鏍?*銆?鍘熷洜寰堢洿鎺ワ細灏忕背鐢ㄧ殑鏄嚜宸辩殑浠ｇ爜鏍戯紝婧愮爜 token 涓嶅悓 鈫?鍝堝笇涓嶅悓銆?
杩欐剰鍛崇潃**浠讳綍**鍩轰簬 AOSP tag 鑷紪璇戠殑 GKI 鍐呮牳锛岄兘涓嶅彲鑳介€氳繃 CRC 鏍￠獙锛?鎵€鏈?`vendor_dlkm` 妯″潡閮戒細琚嫆缁濓紝璁惧鐩存帴榛戝睆锛堟樉绀恒€丟PU銆乄iFi銆佽Е鎽稿叏閮ㄨ捣涓嶆潵锛夈€?
鍥犳 `patches/0001-kernel-module-skip-symbol-crc-compare.patch` 鎶?`kernel/module/version.c` 閲岀殑 `check_version()` 鏀规垚鐩存帴杩斿洖 1锛?*鍙烦杩?CRC 鍊肩殑姣斿**銆?
淇濈暀鐨勫畨鍏ㄧ害鏉燂細

- `CONFIG_MODVERSIONS=y` **淇濇寔寮€鍚?*锛歷ermagic 閲岀殑 `modversions` token 蹇呴』瀛樺湪锛?  鍚﹀垯妯″潡浼氬洜涓?vermagic 涓嶅尮閰嶈€屾姤 `Invalid module format`锛?- `CONFIG_GKI_HACKS_TO_FIX=y` **淇濇寔寮€鍚?*锛欰NDROID_KABI 淇濈暀妲芥満鍒朵繚璇佸鍑虹鍙风殑
  缁撴瀯浣撳竷灞€銆佸瓧娈靛亸绉讳笌鍘熷巶涓€鑷达紝杩欐墠鏄ā鍧楃湡姝ｄ緷璧栫殑涓滆タ锛?- `CONFIG_TRIM_UNUSED_KSYMS` **淇濇寔鍏抽棴**锛氫笉瑁佸壀瀵煎嚭绗﹀彿锛孫EM 妯″潡闇€瑕佺殑绗﹀彿鍏ㄩ儴杩樺湪锛?- `CONFIG_RANDSTRUCT` **淇濇寔鍏抽棴**锛氬畠浼氬湪 vermagic 閲屽姞涓€涓拰缂栬瘧鐩稿叧鐨?token銆?
## 2. vermagic锛歵oken 蹇呴』瀵归綈

`include/linux/vermagic.h` 閲?vermagic 鐨勭粍鎴愭槸锛?
```
UTS_RELEASE " " SMP preempt mod_unload modversions ARM64
```

`kernel/module/version.c` 鐨?`same_magic()`锛氬鏋滄ā鍧楀甫 CRC锛坄has_crcs`锛夛紝
浼?*璺宠繃 UTS_RELEASE 杩欎竴娈?*鍐嶆瘮杈冨叾浣?token銆傛墍浠ワ細

- `6.6.118-android15-8-4k` 鍜屽師鍘傜殑 `6.6.118-android15-8-gb9cc6ec16bc8-abogki536571621-4k`
  涓嶄竴鑷?*娌℃湁鍏崇郴**锛堝甯?CRC 鐨勬ā鍧楁潵璇达級锛?- 浣?`SMP` / `preempt` / `mod_unload` / `modversions` / `ARM64` 杩欎簺 token **蹇呴』涓€鑷?*銆?
瀵瑰簲鍒伴厤缃細

| 閫夐」 | 鍊?| 鍘熷洜 |
|---|---|---|
| `CONFIG_MODVERSIONS` | `y` | vermagic 闇€瑕?`modversions` token |
| `CONFIG_PREEMPT` | `y` | vermagic 闇€瑕?`preempt` token锛堝師鍘備篃鏄?PREEMPT锛?|
| `CONFIG_MODULE_UNLOAD` | `y` | vermagic 闇€瑕?`mod_unload` token |
| `CONFIG_SMP` | `y` | vermagic 闇€瑕?`SMP` token |
| `CONFIG_RANDSTRUCT` | `n` | 鍚﹀垯澶氫竴涓殢鏈?token |
| `CONFIG_LOCALVERSION` | `"-android15-8-4k"` | 淇濈暀 `-android15-8` KMI 灏惧反 |

`CONFIG_LOCALVERSION` 杩欎竴椤逛笉鏄?vermagic 闇€瑕佺殑锛岃€屾槸缁?*浜?*鍜?*宸ュ叿**鐪嬬殑锛?SukiSU/KernelSU 绠＄悊鍣ㄣ€乤vbroot 閮介潬 `uname -r` 閲岀殑 `-android15-8` 鍒ゆ柇 KMI generation锛?鍘绘帀灏惧反浼氳褰撴垚銆岄潪 GKI android15-8 鍐呮牳銆嶃€?
## 3. protected exports锛氫负浠€涔堝繀椤诲叧鎺?
Android GKI 瀵广€屽彈淇濇姢绗﹀彿銆嶆湁涓€濂楁満鍒讹紙`kernel/module/gki_module.c`锛夛細

- 妯″潡绛惧悕鏍￠獙閫氳繃锛坄mod->sig_ok == 1`锛夌殑妯″潡鍙互闅忎究鐢ㄧ鍙凤紱
- 绛惧悕娌￠€氳繃锛坄mod->sig_ok == 0`锛屼篃灏辨槸鎵€璋撶殑 *vendor module*锛夌殑妯″潡锛?  **鍙兘鐢ㄥ埆鐨勬湭绛惧悕妯″潡瀵煎嚭鐨勭鍙凤紝鎴栬€?KMI 绗﹀彿琛ㄩ噷銆屾湭鍙椾繚鎶ゃ€嶇殑绗﹀彿**銆?
鑷紪璇戝唴鏍稿彧鏈夎嚜宸辩敓鎴愮殑娴嬭瘯瀵嗛挜锛屾棤娉曢獙璇?OEM 绛惧悕鐨勬ā鍧楋紝
浜庢槸鎵€鏈?`vendor_dlkm` 妯″潡閮藉彉鎴愪簡 "vendor module"锛屽彧鑳界敤鍙楅檺鍒剁殑绗﹀彿闆嗐€?涓€鏃︽煇涓ā鍧楅渶瑕佺殑绗﹀彿钀藉湪 protected exports 鍒楄〃閲岋紝灏变細琚嫆缁濓細

```
<module>: exports protected symbol device_find_any_child
```

`device_find_any_child` 姝ｆ槸灏忕背 WiFi/钃濈墮閾捐矾闇€瑕佺殑绗﹀彿涔嬩竴锛屼簬鏄?WiFi銆佽摑鐗欓潤榛樺け鏁堛€?
澶勭悊鍔炴硶锛堟湰浠撳簱閲囩敤锛夛細

- `CONFIG_MODULE_SIG_PROTECT` 鈫?`n`锛氳繖鏍?`gki_module.o` 鏍规湰涓嶇紪璇戯紝
  `kernel/module/internal.h` 閲岀殑 inline 鍏滃簳瀹炵幇浼氭妸銆屾湭鍙椾繚鎶ょ鍙疯〃涓虹┖銆?  瑙ｉ噴鎴愩€屼粈涔堥兘鍏佽璁块棶銆嶏紝闄愬埗鍏ㄩ儴娑堝け锛?- 鍚屾椂鍒犻櫎 `android/abi_gki_protected_exports_aarch64`锛岄伩鍏嶄换浣曡矾寰勫啀鍘昏瀹冦€?
`CONFIG_MODULE_SIG=y` 淇濇寔寮€鍚紙涓庡師鍘備竴鑷达級锛宍CONFIG_MODULE_SIG_ALL` 淇濇寔鍏抽棴銆?
> 椤哄甫涓€鎻愶細濡傛灉 `CONFIG_UNUSED_KSYMS_WHITELIST` 琚缃紝KMI 绗﹀彿琛ㄥ氨涓嶅啀鏄┖鐨勶紝
> 闄愬埗浼氶噸鏂扮敓鏁堛€俙scripts/50_config.sh` 浼氭樉寮忔柇瑷€瀹冩病鏈夎璁剧疆銆?
## 4. 鍏跺畠蹇呴』淇濇寔涓€鑷寸殑椤?
| 閫夐」 | 鍊?| 鍘熷洜 |
|---|---|---|
| `CONFIG_LTO_NONE`锛堥粯璁わ級 | 淇濇寔 | LTO 妯″紡鍙樹簡锛屼唬鐮佺敓鎴愬拰 CRC 閮戒細鍙?|
| `CONFIG_CFI_CLANG` | `y` | 涓庡師鍘備竴鑷?|
| `CONFIG_ARM64_4K_PAGES` | `y`锛堥粯璁わ級 | 鍘熷巶鏄?4K 椤?|
| `CONFIG_HZ_250` | `y` | 鍘熷巶 `CONFIG_HZ=250` |
| `CONFIG_GKI_HACKS_TO_FIX` | `y` | KABI 淇濈暀妲?|

## 5. 娌″仛浣嗗€煎緱鐭ラ亾鐨勪簨

- **娌℃湁閲嶆柊缂栬瘧 `system_dlkm` / `vendor_dlkm`**锛氭湰浠撳簱鍙骇鍑?`Image`銆?  鐢变簬 zram 鏄?*缂栬繘鍐呮牳**鐨勶紙`CONFIG_ZRAM=y`锛夛紝lz4kd 鎵嶈兘鐪熸鍙敤鈥斺€?  璁惧涓婂師鍘傜殑 `zram.ko` 骞朵笉璁よ瘑 `lz4kd` 杩欎釜绠楁硶銆俵z4kd 琛ヤ竵閲屼篃椤哄甫鎶?  鍐呭缓鐨?`zram`/`zsmalloc`/`lzo` 鍔犺繘妯″潡榛戝悕鍗曪紝閬垮厤鍘熷巶 `zram.ko` 涓庡唴寤?zram 鍐茬獊銆?- **娌℃湁鏀?`init_boot` / `vendor_boot`**锛氳繖涓や釜鍒嗗尯淇濇寔鍘熷巶锛屾墍浠?  Magisk / KernelSU 鐨?ramdisk 娉ㄥ叆銆乿endor 鏈嶅姟閮戒繚鎸佸師鏍枫€?