# kernel_xiaomi_dada_gki

灏忕背 15锛堜唬鍙?**dada**锛孲M8750锛夌殑 GKI 鍐呮牳鏋勫缓浠撳簱锛岀敤 GitHub Actions 鍦ㄤ簯绔紪璇戯紝浜у嚭鍙洿鎺ュ埛鍏ョ殑鍐呮牳銆?
| 椤圭洰 | 鍊?|
|---|---|
| 鏈哄瀷 | 灏忕背 15 / dada / SM8750 |
| 鍩虹嚎 | Google 瀹樻柟 ACK `android15-6.6` |
| 鍐呮牳鐗堟湰 | **6.6.118** |
| KMI | **android15-8**锛坄6.6.118-android15-8`锛?|
| 椤甸潰澶у皬 | 4K锛坄CONFIG_ARM64_4K_PAGES`锛屼笌鍘熷巶涓€鑷达級 |
| 缂栬瘧鍣?| AOSP 瀹樻柟 clang `r510928`锛堜笌璇?tag 鍙戝竷鏃朵竴鑷达級 |
| 婧愮爜 tag | `android15-6.6-2026-01_r37`锛堝彲鍒囨崲锛岃涓嬶級 |
| 鏋勫缓鏂瑰紡 | 鍘熺敓 `make`锛堜笉鐢?Bazel/Kleaf锛夛紝鍑犲垎閽熷嚭闀滃儚 |

> 涓庡師鍘?`vendor_dlkm` / `system_dlkm` 妯″潡鐨勫吋瀹规€ф槸杩欎釜浠撳簱鏈€鏍稿績鐨勯儴鍒嗭紝
> 鍋氭硶鍜屽師鍥犻兘鍐欏湪 [docs/KMI.md](docs/KMI.md)锛?*鏀瑰姩閰嶇疆鍓嶈鍏堣涓€閬?*銆?
---

## 鐗规€?
| 鐗规€?| 鐘舵€?| 璇存槑 |
|---|---|---|
| **SukiSU**锛坮oot锛?| 鉁?鍐呯疆 | `SukiSU-Nova/SukiSU-Nova` 鐨?`builtin` 鍒嗘敮锛屽浐瀹氬埌 `6c5603f0` |
| **SUSFS**锛坮oot 闅愯棌锛?| 鉁?鍐呯疆 | `gitlab.com/simonpunk/susfs4ksu`锛屽垎鏀?`gki-android15-6.6`锛屽浐瀹氬埌 `8224c73` |
| **KPM** | 鉁?鍐呯疆 | `CONFIG_KPM=y`锛岄殢 SukiSU `builtin` 鍒嗘敮鎻愪緵 |
| **zstd 璐熷帇缂╃瓑绾?* | 鉁?鍐呯疆 | `crypto/zstd.c` 澧炲姞 `comp_level` 妯″潡鍙傛暟锛屾敮鎸?`-1`銆乣-2` 绛夎礋绛夌骇 |
| **绾?lz4kd zram** | 鉁?鍐呯疆 | zram 缂栬繘鍐呮牳锛岄粯璁ゅ帇缂╃畻娉?`lz4kd`锛屼笉鍚敤鍏跺畠绠楁硶 |
| **WSF 闃查檷绾э紙鍐呭缓閿侊級** | 鉁?鍐呯疆 | 鏈粨搴撹嚜鐮斿疄鐜帮紝璇箟涓庣敤娉曡 [docs/WSF.md](docs/WSF.md) |
| 鍐呭瓨/鍘嬬缉璋冧紭 | 鉁?| 鍐呭瓨瑙勬暣銆並SM銆丩RU_GEN銆乀HP銆亃ram writeback 绛夊父瑙勯」 |

---

## 瑙﹀彂缂栬瘧

浠撳簱鍙湁涓€涓墜鍔ㄥ伐浣滄祦锛?*Actions 鈫?Build Xiaomi 15 (dada) GKI kernel 鈫?Run workflow**銆?
鍙€夐」锛?
| 杈撳叆 | 榛樿 | 璇存槑 |
|---|---|---|
| `kernel_tag` | `android15-6.6-2026-01_r37` | 婧愮爜 tag銆俙r37`/`r38`/`r1` **閮芥槸 6.6.118**锛屽彧鏄洖琛ョ殑琛ヤ竵鏁伴噺涓嶅悓锛沗r37` 鐨勪唬鐮佹渶鎺ヨ繎鍘熷巶鍥轰欢鐨勬瀯寤烘棩鏈?|
| `use_susfs` | `true` | 鏄惁闆嗘垚 SUSFS |
| `use_kpm` | `true` | 鏄惁鍚敤 KPM |
| `use_lz4kd` | `true` | 鏄惁闆嗘垚 lz4kd |
| `use_wsf` | `true` | 鏄惁缂栬瘧 WSF 闃查檷绾ч攣 |
| `kernel_name` | `Mi15-Dada` | 浜х墿鏂囦欢鍚?|
| `formats` | `bootimg,anykernel,image` | 浜х墿鏍煎紡 |
| `publish_release` | `false` | 鏄惁鍚屾椂鍙戝竷涓€涓?GitHub Release |

涔熷彲浠ュ湪鏈湴鐩存帴瑙﹀彂锛?
```bash
gh workflow run Build_Kernel.yml -R cnxysoft/kernel_xiaomi_dada_gki \
  -f kernel_tag=android15-6.6-2026-01_r37 -f publish_release=true
```

---

## 浜х墿

缂栬瘧鎴愬姛鍚庯紝鍦?**Actions 鈫?鏈杩愯 鈫?Artifacts** 閲屼笅杞?`Mi15-Dada-<tag>-susfs`锛坺ip锛夛紝瑙ｅ紑鍚庡寘鍚細

| 鏂囦欢 | 鐢ㄩ€?|
|---|---|
| `boot.img` | 鐩存帴鍒?`boot` 鍒嗗尯锛堝唴鏍稿垎鍖猴紝header v4锛屽彧鍚?kernel锛?|
| `AnyKernel3-Mi15-Dada-6.6.118-android15-8-4k.zip` | Recovery / SukiSU / KernelSU 绠＄悊鍣ㄩ噷鐩存帴鍒?|
| `Image-Mi15-Dada-6.6.118-android15-8-4k` | 瑁稿唴鏍搁暅鍍忥紝鑷繁閲嶆柊鎵撳寘鐢?|
| `vbmeta_disabled.img` | 鍙€夛紝璁╁凡瑙ｉ攣鐨?bootloader 鎺ュ彈鏈鍚嶇殑 boot 闀滃儚 |
| `build-info.txt` | 鏈缂栬瘧鐨勭増鏈俊鎭?|

---

## 鍒峰叆鏂规硶

> **鍏堝浠藉師鍘?`boot.img`**锛坄fastboot flash backup` 鎴栦粠鍘熷巶鍥轰欢閲屾彁鍙栵級銆?> 鍒峰潖鍙樼爾鐨勮铂浠昏嚜璐燂紱鏈粨搴撶殑鍐呮牳鍙仛鏈湴缂栬瘧楠岃瘉锛?*娌℃湁鍦ㄧ湡鏈轰笂鍋氳繃瀹屾暣娴嬭瘯**銆?
### 鏂瑰紡涓€锛歠astboot锛堟帹鑽愬厛璇曡繖涓級

```bash
adb reboot bootloader
fastboot devices

# 灏忕背 15 鐨?bootloader 浼氭牎楠?boot 鍒嗗尯鐨?AVB 绛惧悕锛岃嚜缂栬瘧闀滃儚娌℃湁 OEM 绛惧悕锛?# 闇€瑕佸厛鍒蜂竴涓叧闂牎楠岀殑 vbmeta锛堜粎鍦ㄥ凡瑙ｉ攣鐨勮澶囦笂鏈夋晥锛?fastboot flash --disable-verity --disable-verification vbmeta vbmeta_disabled.img

fastboot flash boot boot.img
fastboot reboot
```

濡傛灉 `fastboot flash boot boot.img` 鍚庡崱鍦ㄥ紑鏈虹敾闈㈡垨鐩存帴杩?fastboot锛?
1. 鍏堢‘璁?`fastboot getvar unlocked` 杈撳嚭 `unlocked`锛?2. 鐢ㄥ師鍘?`boot.img` 鍏堝埛鍥炲幓楠岃瘉 bootloader 鏈韩娌￠棶棰橈紱
3. 纭宸叉寜涓婇潰鍒蜂簡鍏抽棴鏍￠獙鐨?vbmeta銆?
### 鏂瑰紡浜岋細Recovery / 绠＄悊鍣ㄥ埛 AnyKernel3

鐢?SukiSU / KernelSU 绠＄悊鍣ㄨ嚜甯︾殑銆屽埛鍏ュ唴鏍搞€嶅姛鑳斤紝鎴栬€呭湪浠绘剰 TWRP/OrangeFox recovery 閲屽埛
`AnyKernel3-*.zip`锛堣剼鏈彧鏀?`boot`锛屼笉鍔?`init_boot` 鍜?`vendor_boot`锛夈€?
---

## 涓婃満鍚庣殑鍙皟椤?
```bash
# zstd 鍘嬬缉绛夌骇锛堣礋鏁?= 蹇€熸ā寮忥紝-1 / -2 閮藉彲浠ワ級
cat /sys/module/zstd/parameters/comp_level     # 鏌ョ湅
echo -1 > /sys/module/zstd/parameters/comp_level

# zram 浣跨敤鐨勫帇缂╃畻娉曪紙鍐呮牳閲岀紪杩涗簡 lz4kd锛?cat /sys/block/zram0/comp_algorithm
echo lz4kd > /sys/block/zram0/comp_algorithm

# 鍐呮牳鐗堟湰锛堢‘璁?KMI 灏惧反杩樺湪锛?uname -r        # 鏈熸湜 6.6.118-android15-8-4k
```

---

## 浠撳簱缁撴瀯

```
.github/workflows/Build_Kernel.yml   浜戠紪璇戞祦姘寸嚎
config/dada.config                   鏈湴閰嶇疆鐗囨锛堣拷鍔犲埌 gki_defconfig锛?patches/0001-...crc-compare.patch    璺宠繃 OEM 妯″潡鐨勭鍙?CRC 姣斿
patches/0002-...zstd-negative.patch  zstd 璐熷帇缂╃瓑绾?patches/0003-...wsf-antidowngrade.patch  WSF 闃查檷绾ч攣锛堥┍鍔?+ Kconfig锛?scripts/00_fetch_kernel.sh           涓嬭浇骞舵牎楠屽唴鏍告簮鐮侊紙6.6.118 / KMI android15-8锛?scripts/10_toolchain.sh              涓嬭浇瀹樻柟 clang r510928
scripts/20_apply_sukisu_susfs.sh     闆嗘垚 SukiSU + SUSFS
scripts/30_apply_lz4kd.sh            闆嗘垚 lz4kd
scripts/40_apply_patches.sh          搴旂敤鏈粨搴撶殑琛ヤ竵
scripts/50_config.sh                 搴旂敤鏈湴閰嶇疆
scripts/60_build.sh                  make gki_defconfig && make Image
scripts/70_verify.sh                 鏍￠獙浜х墿閲岀殑鐗规€?scripts/80_package.sh                鐢熸垚 boot.img / AnyKernel3 / Image
scripts/mkbootimg.py                 鑷繁瀹炵幇鐨?boot image v4 鎵撳寘鍣?docs/KMI.md                          妯″潡鍏煎鎬т笌 KMI 璇存槑
docs/WSF.md                          WSF 闃查檷绾ч攣璇存槑
```

---

## 宸查獙璇?/ 鏈獙璇?
**宸查獙璇侊紙鏈湴瀵圭湡瀹炵殑 6.6.118 婧愮爜鏍戝仛杩囨鏌ワ級**

- `android15-6.6-2026-01_r37 / r38 / r1` 涓変釜 tag 鐨?`SUBLEVEL` 閮芥槸 **118**锛宍KMI_GENERATION` 鏄?**8**锛?- SUSFS 琛ヤ竵銆乴z4kd 琛ヤ竵銆佹湰浠撳簱涓変釜琛ヤ竵鍦?**6.6.118 鐪熸爲涓?patch 鍏ㄩ儴骞插噣搴旂敤**锛堝彧鏈夎鍙峰亸绉?fuzz锛屾棤澶辫触 hunk锛夛紱
- `crypto/zstd.c`銆乣kernel/module/version.c`銆乣kernel/module/gki_module.c`銆乣drivers/block/zram/Kconfig` 绛夊叧閿枃浠跺凡閫愯鏍稿锛?- 妯″潡鍔犺浇璺緞锛坴ermagic銆乣same_magic()`銆乣check_version()`銆乸rotected exports 鏈哄埗锛夊凡瀵圭潃婧愮爜纭銆?
**鏈獙璇?*

- **娌℃湁鍦ㄧ湡鏈轰笂鍒疯繃**锛氭湰杞病鏈?Xiaomi 15 璁惧鍙敤锛屼骇鐗╁彧鍋氬埌銆岀紪璇戦€氳繃 + 闈欐€佹牎楠岄€氳繃銆嶏紱
- AVB锛歚vbmeta_disabled.img` 鑳藉惁琚皬绫?15 鐨?ABL 鎺ュ彈鏈仛瀹炴満楠岃瘉锛堜笉鍚?ROM/瑙ｉ攣鐘舵€佽〃鐜板彲鑳戒笉鍚岋級锛?- WSF 闃查檷绾ч攣榛樿鏄?*鍏抽棴**鐨勶紙娌℃湁鎸囧畾閿佸垎鍖猴級锛屽彧鏈夋寚瀹?`wsf.lock_dev=` 鍚庢墠浼氱敓鏁堬紝瑙?[docs/WSF.md](docs/WSF.md)锛?- `memcomp`锛?.12 鈫?6.6 鍥炵Щ锛変笉鍦ㄦ湰杞寖鍥村唴锛岃涓嬮潰鐨勮鏄庛€?
---

## 鍏充簬 memcomp锛堜笅涓€杞級

`memcomp`锛坢emory compaction 鐨勩€屽绾?鍙洖鏀跺唴瀛樺帇缂┿€嶅疄鐜帮級鐩墠鍙湁 6.12 鍐呮牳绾跨殑鐗堟湰锛?娌℃湁 6.6 鐨勫疄鐜般€傚洖绉诲埌 6.6 鐨勫彲琛屾€ц瘎浼帮細

- **鍙鎬э細涓瓑鍋忛珮锛屼絾涓嶆槸绾惉浠ｇ爜銆?* 6.12 鐨?memcomp 渚濊禆 `mm/` 閲屼竴鎵硅緝鏂扮殑鍩虹璁炬柦
  锛堟柊鐨?compaction 缁熻鎺ュ彛銆乣mm/page_alloc` 鐨勬柊鍥炴敹璺緞銆乣MTHP`/ folio 鐩稿叧鏀瑰姩銆佹柊鐨?  `vmstat` 璁℃暟锛夛紝6.6 涓婅繖浜涙帴鍙ｅ舰鎬佷笉鍚岋紝闇€瑕侀€愪釜鏀瑰啓鑰屼笉鏄洿鎺?`git cherry-pick`銆?- **闅剧偣锛?*
  1. `struct mm_struct` / `vm_area_struct` 瀛楁鍙樺寲浼氬奖鍝?KMI 鈥斺€?濂藉湪 GKI 鐨?     `CONFIG_GKI_HACKS_TO_FIX` + ANDROID_KABI 淇濈暀妲芥満鍒跺彲浠ユ妸鏂板瀛楁濉炶繘淇濈暀鍖猴紝
     涓嶇牬鍧?OEM 妯″潡鐨?ABI锛涜繖闇€瑕佷汉宸ユ牳瀵逛繚鐣欐Ы鐢ㄩ噺銆?  2. memcomp 浼氭敼鍐?`mm/` 鐨勫洖鏀惰矾寰勶紝灞炰簬楂橀闄╂敼鍔紝瀹规槗寮曞叆 reclaim 鍗℃ / OOM 鍥炲綊锛?     闇€瑕佷笓闂ㄧ殑 stress 娴嬭瘯锛坄stress-ng --vm`銆乣mm-tests`锛夛紝涓嶈兘鍙湅鑳界紪璇戙€?  3. 涓?`CONFIG_LRU_GEN`銆乣CONFIG_COMPACTION` 鐨勪氦浜掕閲嶆柊楠岃瘉銆?- **寤鸿鍋氭硶锛?* 涓嬩竴杞厛鎶?memcomp 鎷嗘垚銆岀函閰嶇疆椤瑰紑鍏炽€嶏紙鍏堜笉绉绘浠ｇ爜锛夛紝
  鐒跺悗鎸?`mm/compaction.c` 鈫?`mm/vmscan.c` 鈫?`mm/page_alloc.c` 鐨勯『搴忓垎鍧楀洖绉伙紝
  姣忎竴姝ラ兘鍑哄彲鍒风殑澧為噺鐗堟湰銆?
---

## 涓婃父涓庤嚧璋?
- [Android Common Kernel](https://android.googlesource.com/kernel/common) 鈥?鍩虹嚎鍐呮牳
- [SukiSU-Nova](https://github.com/SukiSU-Nova/SukiSU-Nova) 鈥?root 鏂规锛坄builtin` 鍒嗘敮锛?- [simonpunk/susfs4ksu](https://gitlab.com/simonpunk/susfs4ksu) 鈥?SUSFS root 闅愯棌
- [SukiSU-Nova/SukiSU_patch](https://github.com/SukiSU-Nova/SukiSU_patch) 鈥?lz4kd 鍘嬬缉绠楁硶
- [osmosis0/AnyKernel3](https://github.com/osm0sis/AnyKernel3) 鈥?鍒锋満鍖呮ā鏉?- [Re-s/Mi15-Droidspaces-Kernel](https://github.com/Re-s/Mi15-Droidspaces-Kernel) 鈥?鍚屾満鍨嬶紙灏忕背 15锛塊MI/妯″潡鍏煎鎬х爺绌讹紝鏈粨搴撶殑 `check_version()` 澶勭悊鏂瑰紡鍙傝€冧簡瀹冪殑瀹炴祴缁撹

## 璁稿彲璇?
鍐呮牳鐩稿叧琛ヤ竵涓庤剼鏈互 GPL-2.0/GPL-3.0 鎺堟潈鍙戝竷锛岃瑙?[LICENSE](LICENSE)銆?